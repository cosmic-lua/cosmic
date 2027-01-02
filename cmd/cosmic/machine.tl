--- The `machine` verb: [`cosmic.machine`] with its disk, keys and services.

local Child = require("cosmic.child")
local Commands = require("cosmic.child.srv")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Draw = require("cosmic.draw.srv")
local type Dump = require("cosmic.volume.srv")
local Env = require("cosmic.env")
local type Member = require("cosmic.tailnet.member")
local type Factotum = require("cosmic.factotum.srv")
local Failure = require("cosmic.failure")
local Files = require("cosmic.tailscale.srv")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local type FsSrv = require("cosmic.fs.srv")
local Machine = require("cosmic.machine")
local Net = require("cosmic.net")
local Mounts = require("internal.cosmic.mounts")
local Offers = require("cosmic.tailscale.offers")
local Pages = require("internal.cosmic.page_stream")
local Poll = require("cosmic.poll")
local Programs = require("cosmic.proc.srv")
local Service = require("cosmic.service")
local Signal = require("cosmic.signal")
local Stream = require("cosmic.stream")
local Verb = require("cmd.cosmic.help.machine")
local Volume = require("cosmic.volume")
local Wasm = require("internal.cosmic.wasm")
local Unix = require("cosmic.net.unix.srv")
local bare = require("internal.build.bare")
local ninep_address = require("internal.cosmic.ninep_address")
local type machine_page = require("cmd.cosmic.machine_page")
local verb_spec = require("cmd.cosmic.verb_spec")
local type KeysPage = require("cosmic.factotum.page")
local type volume_server = require("internal.cosmic.volume_server")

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

--- Where a machine's own files are, for its programs: a name that no system has.
local HOME <const> = "/machine"

--- What `--service` calls the commands and the Unix sockets of this computer.
local COMMANDS <const> = "/cmd"
local UNIX <const> = "/net/unix"

--- Where the sockets of what the machine gives are.
local MACHINE <const> = Service.MACHINE

--- Where the sockets of the services that its programs run are.
local POSTS <const> = "/srv"

--- The folders of those two in the directory of a machine.
local OWN_SOCKETS <const>, POSTED_SOCKETS <const> = "/dev", "/srv"

--- Where the files of this computer are, without the disk of the machine, until they are at [`MACHINE`].
local HOST <const> = "/machine-host"

--- How many bytes the key of an encrypted file has.
local KEY <const> = 32

--- How long the program that serves a disk has to answer as the machine starts.
local ANSWER_NS <const> = Clock.seconds(30)

--- Goes to the root of the disk, which is mounted at [`HOME`] and is the home of the programs from here on. With `own`, the
--- settings of the person are not those of the programs.
local function live_at_home(own: boolean): (true) | (nil, Failure)
  -- What can be made again stays out of the disk, as the start of a program for every platform keeps a file there that
  -- the system runs.
  local cache, _ = Fs.program_cache_dir("cosmic", { make = false })
  if cache ~= nil then assert(sys.setenv("XDG_CACHE_HOME", Fs.dirname(cache))) end
  local path = Env.read("PATH")
  assert(sys.setenv("PATH", HOME .. "/bin" .. (if path ~= nil and path ~= "" then ":" .. path else "" end)))
  -- A machine in a machine keeps that of the computer.
  local computers = Env.get("HOME")
  if computers ~= nil and Env.get("COSMIC_HOST_HOME") == nil then
    assert(sys.setenv("COSMIC_HOST_HOME", computers))
  end
  assert(sys.setenv("HOME", HOME))
  if own then
    -- They lead to the keys and the services of the person. Without them, both are below the home.
    assert(sys.unsetenv("XDG_CONFIG_HOME"))
    assert(sys.unsetenv("XDG_STATE_HOME"))
  end
  assert(sys.setenv("PWD", HOME))
  local there, chdir_why, errno = sys.chdir(HOME)
  if not there then return nil, Failure.of_errno(errno, chdir_why, HOME) end
  return true
end

--- Opens the volume at `file`, with `key` where it is encrypted, and goes to its root ([`live_at_home`]). Returns the volume, which
--- stays open as long as this program runs, or nil and a Failure. Only this program opens its file, and serves it to the others
--- ([`Offered.open`]).
local function live_in(file: string, key: string?, own: boolean): (Volume.Open) | (nil, Failure)
  local volume, unopened = Volume.open(file, { key = key, exclusive = true })
  if volume == nil then return nil, unopened end
  local mounted, why = volume:mount(HOME)
  if not mounted then return nil, why end
  local home, homeless = live_at_home(own)
  if home == nil then return nil, homeless end
  return volume
end

--- Mounts the disk that another program serves at `address`, and goes to its root ([`live_at_home`]), in a task of [`Poll.run`].
local function live_far(address: Net.Address | string): (Directory.Served) | (nil, Failure)
  local function mounted(part: string?): (Directory.Served) | (nil, Failure)
    return Directory.mount(HOME, address, { part = part, cache = true, connect_ns = ANSWER_NS })
  end
  local disk, why = mounted(nil)
  if disk == nil then return nil, why end
  if Fs.stat(HOME .. MACHINE) ~= nil and Fs.stat(HOME .. HOME) ~= nil then
    -- These are all files of a machine, as `--serve` gives them. Its disk is among them.
    disk:close()
    local its, unmounted = mounted(HOME:sub(2))
    if its == nil then return nil, unmounted end
    disk = its
  end
  local home, homeless = live_at_home(false)
  if home == nil then
    disk:close()
    return nil, homeless
  end
  return disk
end

--- Returns the address that `word` is, a URL or `unix:PATH`, or false for the path of a file. Returns nil and the reason if no disk can be there.
local function address_of(word: string): (Net.Address | string | false) | (nil, string)
  local path = word:match("^unix:(.+)")
  if path ~= nil then return Net.unix(path) end
  if word:match("^%a[%w+.-]*://") == nil then return false end
  local trouble = ninep_address.trouble(word)
  if trouble ~= nil then return nil, trouble end
  return word
end

--- Returns `path` from the root. No file needs to be there yet, unlike for [`Fs.absolute`].
local function from_root(path: string): (string) | (nil, Failure)
  if path:sub(1, 1) == "/" then return path end
  local here, why, errno = sys.getcwd()
  if here == nil then return nil, Failure.of_errno(errno, why, ".") end
  return here .. "/" .. path
end

--- Makes the folders for the sockets of a machine in its `directory`.
local function make_folders(directory: string): (true) | (nil, Failure)
  for _, folder in ipairs({ OWN_SOCKETS, POSTED_SOCKETS }) do
    local made, why = Fs.mkdirs(directory .. folder, 0x1c0)
    if made == nil then return nil, why end
  end
  return true
end

--- Returns the directory of the machine `name`, with the folders of its sockets in it, which it makes.
local function directory_of(name: string): (string) | (nil, Failure)
  local state, why = Fs.state_dir("cosmic")
  if state == nil then return nil, why end
  local own = state .. "/machines/" .. name
  local made, unmade = make_folders(own)
  if made == nil then return nil, unmade end
  return own
end

--- Returns the name of the socket at `path`: the name of the file without `.sock`.
local function name_of(path: string): string
  local file = path:match("[^/]*$") or ""
  return file:match("^(.+)%.sock$") or file
end

--- Returns the path of the socket that `given` names: a path if it has a `/`, or else the name of a service.
local function socket_of(given: string): (string) | (nil, Failure)
  if given:find("/", 1, true) ~= nil then return from_root(given) end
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
      local whole, why = from_root(one)
      if whole == nil then return nil, why end
      path = whole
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

--- Says that the programs do not have `path`.
local function lacks(path: string, why: Failure)
  bare.err("cosmic: machine: no " .. path .. ": " .. bare.escape(why.message, { strict_utf8 = true }))
end

--- Has the files of each service in the folder `sockets` at `at` for this process alone: who has its files from another computer cannot connect
--- to a socket there. The programs have the sockets.
local function shows_services(sockets: string, at: string): (true) | (nil, Failure)
  local volume_calls = require("internal.cosmic.volume_calls")
  local place = sockets .. "/.files"
  local own = require("internal.cosmic.served_files").own(require("internal.cosmic.service_tree").new(sockets))
  local mounted, why, errno = volume_calls.mount(own, place)
  if not mounted then return nil, Failure.of_errno(errno, why, place) end
  local bound, unbound = Directory.bind(place, at, { order = "before" })
  if bound == nil then return nil, unbound end
  return Directory.unmount(place)
end

--- Has the services that programs run at [`POSTS`]. If the computer has files there, they stay, and come first: the person can keep a home or
--- the data of a service there, and start the machine among them.
local function joins_posts(): (true) | (nil, Failure)
  local posted, computers = MACHINE .. POSTED_SOCKETS, MACHINE .. "/host" .. POSTS
  if Fs.stat(computers) == nil then return Directory.bind(posted, POSTS) end
  -- In another machine, that one's services are there until now.
  local there, why = Directory.bind(computers, POSTS)
  if there == nil then return nil, why end
  return Directory.bind(posted, POSTS, { order = "after" })
end

--- The name of the tailnet's state beside the keys.
local TAILNET <const> = "tailnet"

--- The state of this machine on a tailnet, beside its keys. Without keys it is in memory alone.
local class TailnetState is Member.State
  --- Returns the keys, or nil if they are not open.
  keys: function(): Factotum.Keys?
  --- The path of the file whose lock shows which machine is the node, or nil if no other machine can have the keys.
  lock?: string
  mut text: string | false
  --- The open file of the lock, or -1.
  mut fd: integer

  function read(self): (string | false) | (nil, Failure)
    local keys = self.keys()
    if keys == nil then return self.text end
    return keys:state(TAILNET)
  end

  function write(self, text: string): (true) | (nil, Failure)
    local keys = self.keys()
    if keys ~= nil then return keys:keep(TAILNET, text) end
    self.text = text
    return true
  end

  function take(self): (boolean) | (nil, Failure)
    local path = self.lock
    if path == nil or self.keys() == nil then return true end
    local fd, why, errno = sys.open(path, sys.O_RDWR | sys.O_CREAT, 0x180)
    if fd == nil then return nil, Failure.of_errno(errno, why, path) end
    local held, unheld, lock_errno = sys.flock(fd, "exclusive", 0)
    if held then
      self.fd = fd
      return true
    end
    local _, _ = sys.close(fd)
    if lock_errno == sys.ETIMEDOUT then
      return false
    end
    return nil, Failure.of_errno(lock_errno, unheld, path)
  end

  function release(self)
    if self.fd >= 0 then local _, _ = sys.close(self.fd) end
    self.fd = -1
  end
end

--- What the programs of this machine have as files.
local class Offered
  mut served: mut {Directory.Served}
  --- The disk of the machine, if this program alone can open its file.
  mut disk?: Volume.Open
  --- Where the disk is if another program serves it, and that disk once it is mounted.
  far_at?: Net.Address | string
  mut far?: Directory.Served
  --- What gives the disk to the programs and to other machines, and its snapshots.
  mut disk_served?: volume_server.Served
  mut dump?: Dump.Open
  --- The directory of the machine, with the folders of its sockets. Nil in another machine, whose services its programs then have.
  mut directory?: string
  --- Whether that directory is one for this run alone, which `open` makes and `close` removes.
  mut temporary: boolean
  --- Whether the machine has a name.
  named: boolean
  --- The name that it asks for on a tailnet, or nil for the usual one.
  tailnet_name?: string
  --- The database of the person's keys.
  keys_at?: string
  --- The key of that database if the client gave both; nil for the keys of this computer.
  keys_key?: string
  --- The person's keys, once they are open.
  mut keys?: Factotum.Keys
  --- This machine as a member of a tailnet.
  mut member?: Member.Membership
  --- The services that this machine offers on its tailnet.
  mut offers?: Offers
  --- The path of the socket where other programs have all files of this machine; nil if none was asked for.
  all_at?: string
  mut all?: FsSrv.Served

  --- Gives the files `at` as the service `name`, at [`MACHINE`].
  function offers_as(self, name: string, at: Service.At): (true) | (nil, Failure)
    local served, why = Directory.listen(Net.unix(assert(self.directory) .. OWN_SOCKETS .. "/" .. name), at, { stale = "replace" })
    if served == nil then return nil, why end
    self.served[#self.served + 1] = served
    return true
  end

  --- Gives the services that the machine always has, and then those that it can lack, which it says. Returns nil and a Failure if the programs
  --- cannot have a service of the machine.
  function offers_own(self, directory: string): (true) | (nil, Failure)
    local sockets, posted = directory .. OWN_SOCKETS, directory .. POSTED_SOCKETS
    if Wasm.here then
      -- The page puts there what it gives its machine, and the services of the computer in `host`. All its programs have one `/srv`.
      for _, folder in ipairs({ MACHINE .. "/host", POSTS }) do
        local there, unmade = Fs.mkdirs(folder)
        if there == nil then return nil, unmade end
      end
    end
    local bound, why = Directory.bind(sockets, MACHINE, if Wasm.here then { order = "before" } else nil end)
    if bound == nil then return nil, why end
    -- A machine that was killed can leave one, and this one can have no screen.
    local _, _ = Fs.remove(sockets .. "/draw")
    local services: mut {string: Service.At} = { cmd = Commands.open(), prog = Programs.open() }
    if not Wasm.here then
      local hosted, unhosted = Directory.bind(HOST, MACHINE .. "/host")
      if hosted == nil then return nil, unhosted end
      local there, unmade = Directory.bind(posted, MACHINE .. POSTED_SOCKETS)
      if there == nil then return nil, unmade end
      local joined, unjoined = joins_posts()
      if joined == nil then return nil, unjoined end
    end
    -- The machine in a page that gets no keys does not load their module, and has no node, whose state is beside them.
    local keyed = not Wasm.here or self.keys_key ~= nil
    if keyed then
      local member = self:joins_tailnet()
      local offers = Offers.new(member:offers(), if Wasm.here then POSTS else posted end, function(path: string): string
        -- With `--serve`, this process has files there and no sockets.
        local folder, name = path:match("^(.*)/([^/]+)$")
        -- The computer's own files are first in `/srv`.
        if not Wasm.here and (folder == MACHINE .. POSTED_SOCKETS or (folder == POSTS and Fs.stat(MACHINE .. "/host" .. path) == nil)) then
          return posted .. "/" .. name!
        end
        if folder == MACHINE and Fs.stat(sockets .. "/" .. name!) ~= nil then
          return sockets .. "/" .. name!
        end
        return path
      end)
      self.offers = offers
      if not Wasm.here then services["unix"] = Unix.open() end
      services["tailnet"] = Files.tree(member, offers)
      services["net"] = require("cosmic.net.srv").tree(member:router())
    end
    if self.disk_served ~= nil then
      -- Without a node, no other computer connects to a page.
      if keyed then
        local given, ungiven = self.disk_served!:listen(Net.unix(sockets .. "/disk"), { stale = "replace" })
        if given == nil then return nil, ungiven end
      end
      local dump, undone = require("cosmic.volume.srv").open(HOME, { without = { "/.cache" } })
      if dump == nil then
        lacks(MACHINE .. "/dump", undone)
      else
        self.dump = dump
        services["dump"] = dump.at
      end
    end
    if keyed then
      local at, unopened = self:opens_keys()
      if at ~= nil then
        services["keys"] = at
      elseif self.named or self.keys_key ~= nil then
        -- The keys that the client gave, and those of a machine with a name, must be there.
        return nil, Failure.within(unopened, "the keys")
      else
        lacks(MACHINE .. "/keys", unopened)
      end
    end
    for name, at in pairs(services) do
      local offered, unoffered = self:offers_as(name, at)
      if offered == nil then return nil, unoffered end
    end
    if self.member ~= nil then self.member!:start() end
    return true
  end

  --- Returns this machine as a member of a tailnet, which it is not yet.
  function joins_tailnet(self): Member.Membership
    local state: TailnetState = { keys = function(): Factotum.Keys? return self.keys end, text = false, fd = -1,
      -- One page alone has its storage, which takes no other file than a database.
      lock = if self.keys_at ~= nil and not Pages.browser then self.keys_at .. "-tailnet" else nil end }
    -- The machine in a page loads each module over the network.
    local member = require("cosmic.tailnet.member").new({
      state = state,
      name = self.tailnet_name,
      stored = function(server: string): (string | false) | (nil, Failure)
        local keys = self.keys
        if keys == nil then return false end
        return keys:auth_key(server)
      end,
      log = function(line: string)
        -- A program can draw on that terminal.
        if not sys.isatty(2) then
          bare.err("cosmic: machine: tailnet: " .. bare.escape(line, { strict_utf8 = true }))
        end
      end,
    })
    self.member = member
    return member
  end

  --- Makes a directory for this run alone.
  function makes_directory(self): (string) | (nil, Failure)
    local directory, why = Fs.mkdtemp("cosmic-machine-")
    if directory == nil then return nil, why end
    self.directory = directory
    local made, unmade = make_folders(directory)
    if made == nil then return nil, unmade end
    return directory
  end

  --- Gives the programs the screen of the client, as the service `draw`.
  function offers_screen(self, at: Service.At): (true) | (nil, Failure)
    if self.directory == nil then return nil, Failure.new("the machine has no services") end
    return self:offers_as("draw", at)
  end

  --- Opens the keys, and returns their files. All programs of this machine that start from then on reach the network
  --- through the proxy that puts the keys in.
  function opens_keys(self): (Service.At) | (nil, Failure)
    local path = self.keys_at
    if path == nil then return nil, Failure.new("HOME is not set, and the keys are kept there") end
    local keys, why = require("cosmic.factotum.srv").open(path, { key = self.keys_key })
    if keys == nil then return nil, why end
    self.keys = keys
    local member = self.member
    local env, unproxied = keys:proxy(if member ~= nil then member:router():dialer() else nil end)
    if env == nil then return nil, unproxied end
    local tokens, unread = keys:tokens()
    if tokens == nil then return nil, unread end
    for name, value in pairs(env) do
      assert(sys.setenv(name, value))
    end
    -- A credential that the person set comes first.
    if (Env.get("GITHUB_TOKEN") or "") .. (Env.get("GH_TOKEN") or "") .. (Env.get("GITHUB_APP_CLIENT_ID") or "") == "" then
      for name, value in pairs(tokens) do
        assert(sys.setenv(name, value))
      end
    end
    return keys.at
  end

  --- Puts all files in place, in a task of [`Poll.run`]. A machine whose policy lets it have no socket goes on without them, but for
  --- its disk. Returns nil and a Failure if the programs cannot have that, or if the keys that the client gave cannot be opened.
  function open(self): (true) | (nil, Failure)
    local far_at = self.far_at
    if far_at ~= nil then
      local far, why = live_far(far_at)
      if far == nil then return nil, Failure.within(why, "the disk") end
      self.far = far
    end
    local disk = self.disk
    if disk ~= nil then
      -- A machine with no disk does not load the module, which a page loads over the network.
      local served, why = require("internal.cosmic.volume_server").serve(disk.files)
      if served == nil then return nil, why end
      self.disk_served = served
    end
    if self.temporary then
      local made, why = self:makes_directory()
      if made == nil then
        lacks(MACHINE, why)
        return true
      end
    end
    local directory = self.directory
    if directory == nil then return true end
    local offered, why = self:offers_own(directory)
    if offered ~= nil then return true end
    if self.named or self.keys_key ~= nil then return nil, why end
    lacks(MACHINE, why)
    return true
  end

  --- Puts all files in place as `open` does, and then gives them to who connects at `all_at`. Returns nil and a Failure if `open` does,
  --- or if this program cannot listen there.
  function start(self): (true) | (nil, Failure)
    local opened, why = self:open()
    if opened == nil then return nil, why end
    if Fs.stat(HOST) ~= nil then assert(Directory.unmount(HOST)) end
    local path = self.all_at
    if path == nil then return true end
    local directory = self.directory
    if directory ~= nil then
      local shown, unshown = shows_services(directory .. OWN_SOCKETS, MACHINE)
      if shown == nil then return nil, unshown end
      if not Wasm.here then
        local posted, unposted = shows_services(directory .. POSTED_SOCKETS, MACHINE .. POSTED_SOCKETS)
        if posted == nil then return nil, unposted end
        local joined, unjoined = joins_posts()
        if joined == nil then return nil, unjoined end
      end
    end
    -- The machine in a page loads each module over the network, and seldom needs this one.
    local all, unserved = require("cosmic.fs.srv").listen(Net.unix(path), { stale = "replace" })
    if all == nil then return nil, unserved end
    self.all = all
    return true
  end

  function close(self)
    if self.all ~= nil then self.all!:close() end
    for _, served in ipairs(self.served) do
      served:close()
    end
    local offers = self.offers
    if offers ~= nil then offers:close() end
    -- Its state is beside the keys.
    if self.member ~= nil then self.member!:close() end
    local keys = self.keys
    if keys ~= nil then local _, _ = keys:close() end
    if self.dump ~= nil then self.dump!.close() end
    if self.disk_served ~= nil then self.disk_served!:close() end
    if self.far ~= nil then self.far!:close() end
    local directory = self.directory
    if self.temporary and directory ~= nil then local _, _ = Fs.remove_tree(directory) end
  end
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
  -- Only a machine that serves a page loads the web server: the machine in a page loads each module over the network.
  local page = if port ~= nil then require("cmd.cosmic.machine_page") else nil end
  local keys = if page ~= nil then page.keys(Env.get) else nil end
  local directory: string? = nil
  -- With `--page` and no disk in another machine, it has the services of that one. With `--serve` it has its own, as it can serve only these.
  local temporary = name == nil and (file ~= nil or serve ~= nil or Fs.stat(MACHINE .. "/prog") == nil)
  if name ~= nil then
    local own, nowhere = directory_of(name)
    if own == nil then return undone(nowhere) end
    directory, file = own, own .. "/disk.db"
  end
  local all_at: string? = nil
  if serve ~= nil then
    -- Before the home changes, as above.
    local socket, nowhere = socket_of(serve)
    if socket == nil then return undone(nowhere) end
    -- In a machine, its services are at that path, and then those of this one.
    all_at = if Wasm.here then socket else Mounts.first_name(socket) end
  end
  local disk_key, keys_key, keys_at: string?, string?, string?
  if encrypted then
    local key, unread = given_key("the disk")
    if key == nil then return undone(unread) end
    disk_key = key
  end
  if keys_file ~= nil then
    local key, unread = given_key("the keys")
    if key == nil then return undone(unread) end
    -- Before the directory changes to the disk.
    local whole, nowhere = from_root(keys_file)
    if whole == nil then return undone(nowhere) end
    keys_key, keys_at = key, whole
  elseif directory ~= nil then
    keys_at = directory .. "/keys.db"
  elseif not Wasm.here then
    -- The machine in a page has no keys here, and does not load their module.
    keys_at = require("cosmic.factotum.srv").path(Env.get)
  end
  local shares: Offered = { served = {}, directory = directory, temporary = temporary, named = name ~= nil, tailnet_name = name, member = nil, offers = nil, keys_at = keys_at, keys_key = keys_key, keys = nil, disk = nil, far_at = if far_at ~= nil and far_at ~= false then far_at else nil end, far = nil, disk_served = nil, dump = nil, all_at = all_at, all = nil }
  if not Wasm.here and (temporary or name ~= nil) then
    -- Before the disk is there. In a machine they are not the files of that machine.
    local outer = MACHINE .. "/host"
    local hosted, unhosted = Directory.bind(if Fs.stat(outer) ~= nil then outer else "/" end, HOST)
    if hosted == nil then return undone(unhosted) end
  end
  if file ~= nil and shares.far_at == nil then
    local home, homeless = live_in(file, disk_key, name ~= nil)
    if home == nil then return undone(homeless) end
    shares.disk = home
  end
  if port ~= nil and page ~= nil then
    if keys == nil then
      return undone(Failure.new("HOME is not set, and the page keeps its sign-in there"))
    end
    local served, unserved = page.serve(port, assert(read.line.values["--site"]), keys, services, {
      on_start = function(): (true) | (nil, Failure)
        local started, why = shares:start()
        if started == nil then
          -- `on_end` is not called then, and the tasks of what is there already would go on.
          shares:close()
          return nil, why
        end
        return true
      end,
      on_end = function() shares:close() end,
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
    local _ <close> = Defer.new(function() shares:close() end)
    local opened, unopened = shares:start()
    if opened == nil then
      troubles[1] = unopened
      return
    end
    if not drawn_by_client then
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
    local screen = Draw.screen()
    local drawn, undrawn = shares:offers_screen(screen:files())
    if drawn == nil then lacks(MACHINE .. "/draw", undrawn) end
    local serving = Poll.spawn(function()
      -- The client that gave the key of the keys can add and delete them.
      local own = if keys_key ~= nil then shares.keys else nil end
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
