--- `cosmic lsp`: a Language Server Protocol server for Teal, so an editor shows
--- what `cosmic fix` and `cosmic test` would refuse as it is typed.
---
--- It serves one editor over standard input and output, or, with `--listen
--- [host:]port` or `--socket <path>`, each editor that connects (a session of
--- its own per connection, [`internal.build.lsp.session`]) until SIGHUP, SIGINT or SIGTERM.
--- Messages are JSON-RPC 2.0 framed by a `Content-Length` header, as the
--- protocol's base layer says ([`internal.build.lsp.protocol`]). A session checks a
--- document as a build checks it ([`internal.build.lsp.check`]), its project's modules
--- read from the working database the build stages ([`internal.build.lsp.source`]).
---
--- Over standard input and output it exits 0 after `shutdown`, at `exit` or the
--- stream's end, and 1 at an `exit` or an end that comes without `shutdown`, or
--- a stream that breaks. A listener exits 0 when SIGHUP, SIGINT or SIGTERM stops it,
--- closing every connection still open, and 1 when it cannot listen, a socket
--- file already at its path among the reasons: one a listener that crashed left
--- looks the same as one a live listener whose backlog is full holds, so it is
--- left for a person to remove. A command line it refuses exits 2.
---
--- Its `spec` ([`cmd/cosmic/lsp.tl`]) is `bare`, since standard output is the
--- protocol's, `fresh`: a tool older than the tree (in a project, than the
--- checkout it was built from: [`lsp.holds`]) rebuilds itself first, as `docs`
--- does, and `reads`: where another run holds that tree's working database or
--- its rebuild lock, it starts at once and rebuilds no tool. Where that left
--- the tool unchecked in cosmic's own tree, it stages nothing for the session
--- ([`reboot.unchecked`]) until it holds the tool to the tree again; a project
--- is staged by the tool as it is. Over standard input and output it holds the
--- tool to the tree before each message that stages one, and where the tool is older than the tree and no run holds
--- the locks, it is replaced in its process by the rebuilt tool, which serves
--- the same editor and the same open documents ([`internal.build.lsp.handoff`]); a
--- listener holds nothing to the tree after it started. Complaints go to
--- standard error as `cosmic: lsp: ...`.

local Verb = require("cmd.cosmic.help.lsp")
local Clock = require("cosmic.clock")
local Flags = require("cosmic.flags")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Ip = require("internal.cosmic.ip")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local bare = require("internal.build.bare")
local fresh_tool = require("internal.build.fresh_tool")
local handoff = require("internal.build.lsp.handoff")
local reboot = require("internal.build.reboot")
local protocol = require("internal.build.lsp.protocol")
local session = require("internal.build.lsp.session")

local record lsp
  --- Runs `cosmic lsp` on its arguments and returns its exit status ([`cmd/cosmic/lsp.tl`] registers it).
  run: function(argv: {string}): integer
  --- How a session holds its tool to the tree ([`lsp.reentry`] says how).
  reentry: function(recheck: function(root: string, before_enter: function(): {string:string}?, string): integer?,
    release: function(), seen?: fresh_tool.Seen): function(root: string, state: function(): handoff.Session): integer?
end

local spec = Verb.spec or {}

--- The address `--listen` names: `port` alone is the loopback's, and a
--- host is a numeric IPv4 address or an IPv6 one in brackets.
local function listen_address(word: string): Net.Address?
  local host, port = word:match("^%[(.+)%]:(%d+)$")
  if host ~= nil and Ip.ipv6(host) == nil then return nil end
  if host == nil then
    host, port = word:match("^([^:]+):(%d+)$")
    if host ~= nil and Ip.ipv4(host) == nil then return nil end
  end
  if host == nil then host, port = "127.0.0.1", word:match("^(%d+)$") end
  if port == nil then return nil end
  local number = math.tointeger(tonumber(port))
  if number == nil or number > 65535 then return nil end
  return Net.tcp(host, number)
end

--- Where `address` listens, as a person reads it.
local function named(address: Net.Address): string
  if address.kind == "unix" then return address.path or "" end
  local host = address.host or ""
  if host:find(":", 1, true) ~= nil then host = "[" .. host .. "]" end
  return host .. ":" .. tostring(address.port)
end

--- What has arrived on standard input, read through `reader`
--- without waiting ([`protocol.Poll`]).
local function polled_input(reader: Stream.Reader): protocol.Poll
  return function(): string?, string
    local ready, _ = Poll.readable(0, 0)
    if not ready then return nil, "" end
    local chunk, why = reader:read()
    if chunk == nil then return nil, tostring(why) end
    if chunk == false then return nil, "" end
    return chunk, ""
  end
end

--- What has arrived on `conn`, read without waiting ([`protocol.Poll`]).
local function polled_conn(conn: Net.Conn): protocol.Poll
  return function(): string?, string
    conn:set_timeout(0)
    local chunk, why = conn:read()
    conn:set_timeout(nil)
    if chunk == nil then
      if why.kind == "timeout" then return nil, "" end
      return nil, tostring(why)
    end
    if chunk == false then return nil, "" end
    return chunk, ""
  end
end

--- The connections a listener has open, closed as it stops.
local record Open
  conns: mut {Net.Conn: boolean}
  mut stopping: boolean
end

--- How long a connection has to end once the server stops, after its
--- close: a session in a check ends the check first.
local GRACE_NS <const> = Clock.seconds(5)

--- Serves each editor that connects at `listeners`, a session of its own
--- below `root` each, until SIGHUP, SIGINT or SIGTERM. Returns the exit code.
local function listen(root: string, listeners: {Net.Address}): integer
  local open: Open = { conns = {}, stopping = false }
  local ok, trouble = Net.serve({
    listeners = listeners,
    serve = function(conn: Net.Conn)
      open.conns[conn] = true
      local s = session.new(root, {
        -- A connection the stop closes ends its session, which has no
        -- complaint to make of it.
        err = function(line: string)
          if not open.stopping then bare.err(line) end
        end,
        store = nil,
      })
      local _ = session.serve(s, conn, function(text: string): boolean, string
        local wrote, why = conn:write(text)
        if not wrote then return false, tostring(why) end
        return true, ""
      end, polled_conn(conn))
      open.conns[conn] = nil
    end,
    limits = nil,
    timeout_ns = nil,
    grace_ns = GRACE_NS,
    on_ready = function(addresses: {Net.Address}, _server: Net.Server)
      for _, address in ipairs(addresses) do
        bare.err("cosmic: lsp: listening at " .. named(address))
        if not Net.is_loopback(address) then
          bare.err("cosmic: lsp: warning: " .. named(address) .. " is reached from beyond this " ..
              "host, and any client there reads the files below the root it names, unasked " ..
              "who it is")
        end
      end
    end,
    -- An editor holds its connection open and idle while it runs: the
    -- stop closes every one, or none would end.
    on_stop = function(_server: Net.Server)
      open.stopping = true
      local conns: mut {Net.Conn} = {}
      for conn in pairs(open.conns) do
        conns[#conns + 1] = conn
      end
      for _, conn in ipairs(conns) do
        local _, _ = conn:close()
      end
    end,
  })
  if not ok then
    bare.err("cosmic: lsp: " .. tostring(trouble))
    return bare.failed
  end
  return bare.ok
end

--- Why a listener does not listen at the socket file `path`, or nil
--- when nothing that is a socket is there: a socket file there may be a
--- live listener's, whose full backlog fails a connect as one nothing
--- listens at does, so it is never taken for one left behind. Anything
--- else at `path` is left for the listen to refuse.
local function socket_taken(path: string): string?
  local st, _ = Fs.stat(path)
  if st == nil or st.kind ~= "socket" then return nil end
  return path .. " is a socket file already; remove it if no server is running there"
end

--- Whether a session of the tree at `root` has a tool to hold to a tree: `root` is cosmic's own, or the tool is the
--- own tool of the checkout it was built from ([`fresh_tool.checkout`]), which [`reboot.recheck`] holds it to from a
--- project. A release, or a copy of a tool run from outside its checkout's build directory, is held to none in a project.
--- @param seen how a test has the check see the running tool ([`fresh_tool.Seen`])
function lsp.holds(root: string, seen?: fresh_tool.Seen): boolean
  local standing, _ = reboot.standing(root, seen)
  return standing ~= nil and (standing.own or fresh_tool.checkout(seen) ~= nil)
end

--- How a session holds its tool to the tree ([`session.Options`]'s `reenter`),
--- given `recheck`, the check of the tool ([`reboot.recheck`]), and `release`,
--- what lets this process rebuild again ([`reboot.release_entry`]). A tool held
--- to no tree ([`lsp.holds`]) is not checked. `recheck` is given the hook
--- that, once a rebuild has succeeded and immediately before the exec, writes
--- the session for the successor under a fresh nonce ([`internal.build.lsp.handoff`])
--- and hands the file's path on in its environment, so no file is left by a process
--- that dies during the rebuild; a session that cannot be written is not handed
--- over, and the check fails. It is removed again where the process was not
--- replaced. `release` is called once the first check has returned, not before:
--- a process a reboot entered refuses to rebuild again until then, so a tool
--- that is still stale after a rebuild cannot replace itself in a loop on the
--- message it was handed.
--- @param seen how a test has the check see the running tool ([`fresh_tool.Seen`])
function lsp.reentry(recheck: function(root: string, before_enter: function(): {string:string}?, string): integer?,
                     release: function(), seen?: fresh_tool.Seen): function(root: string,
                       state: function(): handoff.Session): integer?
  local released = false
  return function(root: string, state: function(): handoff.Session): integer?
    local code: integer? = nil
    if lsp.holds(root, seen) then
      local written = ""
      code = recheck(root, function(): {string:string}?, string
        -- The checkout as it stands now: it may have come back since the session started.
        local home = fresh_tool.checkout(seen)
        if home == nil then return nil, "the checkout this tool was built from is gone" end
        local nonce, why = handoff.nonce()
        if nonce == nil then return nil, why end
        local put, put_why = handoff.put(home, nonce, state())
        if put == nil then return nil, put_why end
        written = put
        return { COSMIC_LSP_HANDOFF = put }, ""
      end)
      if written ~= "" then
        local _, _ = Fs.remove(written)
      end
    end
    if not released then
      released = true
      release()
    end
    return code
  end
end

--- Runs the command line `argv`, `lsp` at slot 1, and returns the exit
--- code.
function lsp.run(argv: {string}): integer
  local complain = bare.complainer("lsp", bare.err)
  local refuse = Flags.refuser(Verb, "cosmic lsp", complain)
  local parsed, trouble = Flags.parse(argv, 2, spec)
  if parsed == nil then return refuse(trouble) end
  local given = parsed.words[1]
  if given ~= nil then return refuse("takes no words, given " .. given) end
  local none: {string} = {}
  local listeners: mut {Net.Address} = {}
  for _, word in ipairs(parsed.all["--listen"] or none) do
    local address = listen_address(word)
    if address == nil then
      return refuse("--listen takes [host:]port, a numeric IPv4 host or an IPv6 one in brackets, given " .. word)
    end
    listeners[#listeners + 1] = address
  end
  for _, path in ipairs(parsed.all["--socket"] or none) do
    listeners[#listeners + 1] = Net.unix(path)
  end
  if parsed.set["--stdio"] == true and #listeners > 0 then
    return refuse("--stdio serves one editor, and takes no --listen or --socket")
  end
  local root, root_trouble = Fs.absolute(".")
  if root == nil then
    complain(tostring(root_trouble))
    return bare.failed
  end
  if #listeners == 0 then
    local input = Stream.from_fd(0)
    local options: session.Options = { reenter = lsp.reentry(function(at: string, before_enter: function(): {string:string}?, string): integer?
      return reboot.recheck(argv, at, nil, before_enter)
    end, reboot.release_entry) }
    local resumed: session.State? = nil
    -- A tool a reboot entered serves the session its predecessor handed over,
    -- if it left one, the file its environment names.
    if reboot.entered() then
      local state, why = handoff.take(fresh_tool.checkout() or root, Env.read("COSMIC_LSP_HANDOFF"))
      if why ~= "" then
        complain(why)
        return bare.failed
      end
      if state ~= nil then resumed = session.handed(state, options) end
    end
    return session.serve(resumed or session.new(root, options), input, bare.out, polled_input(input))
  end
  for _, path in ipairs(parsed.all["--socket"] or none) do
    local taken = socket_taken(path)
    if taken ~= nil then
      complain(taken)
      return bare.failed
    end
  end
  return listen(root, listeners)
end

return lsp
