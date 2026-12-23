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
--- closing every connection still open, and 5 when it cannot listen, a socket
--- file already at its path among the reasons: one a listener that crashed left
--- looks the same as one a live listener whose backlog is full holds, so it is
--- left for a person to remove. A command line it refuses exits 2.
---
--- Its `spec` ([`cmd/cosmic/lsp.tl`]) is `bare`, since standard output is the
--- protocol's, `fresh`: a tool older than the tree (in a project, than the
--- checkout it was built from: [`reboot.stale_exit`]) rebuilds itself first, as `docs`
--- does, and `reads`: where another run holds that tree's working database or
--- its rebuild lock, it starts at once and rebuilds no tool. Where that left
--- the tool unchecked in cosmic's own tree, it stages nothing for the session
--- ([`reboot.unchecked`]) until it holds the tool to the tree again; a project
--- is staged by the tool as it is. Over standard input and output it holds the
--- tool to the tree before each message that stages one, and where the tool is older than the tree and no run holds
--- the locks, it is replaced in its process by the rebuilt tool, which serves
--- the same editor and the same open documents ([`internal.build.lsp.handoff`]). A
--- listener asks the same before such a message of any of its editors
--- ([`reboot.outdated`]), of the checkout its tool was built from alone; where
--- that is older, it ends every connection, and the rebuilt tool takes its
--- place at the same addresses, or it listens again itself where the rebuild
--- fails ([`lsp.listening`]): an editor connects again and opens its documents
--- again. Complaints go to standard error as `cosmic: lsp: ...`.

local Verb = require("cmd.cosmic.help.lsp")
local Clock = require("cosmic.clock")
local Flags = require("cosmic.flags")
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

  --- How a listener holds its tool to the checkout it was built from: what a test stands in for.
  record Holding
    --- A digest of the files the tool is older than, nil where it is not or that cannot be told ([`reboot.outdated`]).
    outdated: function(): string?
    --- Replaces the process by the rebuilt tool running `argv`, which is told the files `outdated` it is replaced for, and
    --- returns only where it did not, having said why ([`reboot.recheck`]).
    replace: function(argv: {string}, outdated: string)
  end

  --- Listens at `listeners` until a signal and returns the exit status ([`lsp.listening`] says how it starts again).
  listening: function(root: string, listeners: {Net.Address}, holding: lsp.Holding, replaced_for?: string): integer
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
  mut server?: Net.Server
  --- Where it listens, once it does: the port the system chose for a port 0 among them.
  mut addresses?: {Net.Address}
  --- Set where it stops for the tool to be replaced: the files the tool is older than ([`lsp.Holding`]'s `outdated`).
  mut outdated?: string
end

--- The files a listener stopped for and was not replaced, and when, on the monotonic clock.
local record Tried
  digest: string
  at_ns: integer
end

--- How long a listener that was not replaced goes on with its tool while the checkout does not change: what kept it may be
--- outside the checkout, and each try ends every connection.
local RETRY_NS <const> = Clock.seconds(120)

--- How long a connection has to end once the server stops, after its
--- close: a session in a check ends the check first.
local GRACE_NS <const> = Clock.seconds(5)

--- Serves each editor that connects at `listeners`, a session of its own
--- below `root` each, until SIGHUP, SIGINT or SIGTERM, or until a message that stages the tree finds the tool `outdated`.
--- Returns the exit code, and how it left `open`.
local function listen(root: string, listeners: {Net.Address}, outdated: function(): string?): (integer, Open)
  local open: Open = { conns = {}, stopping = false }
  --- Stops the server where the tool is outdated. The message is handled all the same: its replies find no connection.
  local function hold(_root: string, _state: function(): handoff.Session): integer?
    local server = open.server
    if server == nil or open.stopping then return nil end
    local digest = outdated()
    if digest ~= nil then
      bare.err("cosmic: lsp: this tool is older than the checkout it was built from: ending every connection to replace " ..
          "it; connect again")
      open.outdated, open.stopping = digest, true
      server:stop()
    end
    return nil
  end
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
        reenter = hold,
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
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      open.server, open.addresses = server, addresses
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
    return bare.undone, open
  end
  return bare.ok, open
end

--- Serves editors at `listeners` until a signal, and returns the exit code. Where `holding` says that the tool is older than
--- its checkout, the server stops, every connection with it, and only then is the tool rebuilt and entered: a rebuild runs
--- in no session's task, and the socket files are gone for the successor to make. The successor is given the addresses
--- listened at, a port the system chose among them. Where the process was not replaced, it listens at them again, and is
--- held by the same files again only after [`RETRY_NS`]. Nothing holds the addresses while the tool is rebuilt: where another
--- program took one, the listener ends as one that cannot listen.
--- @param replaced_for the files the listener was replaced for whose place this one takes: a tool still older than those
---   very files after its rebuild is not replaced for them at once again
function lsp.listening(root: string, listeners: {Net.Address}, holding: lsp.Holding, replaced_for?: string): integer
  local tried: Tried? = nil
  if replaced_for ~= nil then tried = { digest = replaced_for, at_ns = Clock.monotonic_ns() } end
  local at = listeners
  while true do
    local code, left = listen(root, at, function(): string?
      local digest = holding.outdated()
      local last = tried
      if last ~= nil and last.digest == digest and Clock.monotonic_ns() - last.at_ns < RETRY_NS then
        return nil
      end
      return digest
    end)
    local digest = left.outdated
    if digest == nil or code ~= bare.ok then return code end
    at = left.addresses or at
    local argv: mut {string} = { "lsp" }
    for _, address in ipairs(at) do
      argv[#argv + 1] = (if address.kind == "unix" then "--socket=" else "--listen=" end) .. named(address)
    end
    holding.replace(argv, digest)
    tried = { digest = digest, at_ns = Clock.monotonic_ns() }
  end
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

--- How a session holds its tool to the tree ([`session.Options`]'s `reenter`),
--- given `recheck`, the check of the tool ([`reboot.recheck`]), and `release`,
--- what lets this process rebuild again ([`reboot.release_entry`]). Nothing is
--- checked where the editor's root is one no tool can be held to
--- ([`reboot.standing`]), as one that is not there. `recheck` is given the hook
--- that, once a rebuild has succeeded and immediately before the exec, writes
--- the session for the successor under a fresh nonce ([`internal.build.lsp.handoff`])
--- and hands the file's path on in its environment, so no file is left by a process
--- that dies during the rebuild; a session that cannot be written is not handed
--- over, and the check fails. It is removed again where the process was not
--- replaced. `release` is called once the first check has returned, not before:
--- a process a reboot entered refuses to rebuild again until then, so a tool
--- that is still stale after a rebuild cannot replace itself in a loop on the
--- message it was handed, but serves on with its own code. That check is the
--- successor's first: it makes none as it starts ([`cmd/cosmic/stale.tl`]).
--- @param seen how a test has the check see the running tool ([`fresh_tool.Seen`])
function lsp.reentry(recheck: function(root: string, before_enter: function(): {string:string}?, string): integer?,
                     release: function(), seen?: fresh_tool.Seen): function(root: string,
                       state: function(): handoff.Session): integer?
  local released = false
  return function(root: string, state: function(): handoff.Session): integer?
    local code: integer? = nil
    local standing, _ = reboot.standing(root, seen)
    if standing ~= nil then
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
  if parsed == nil then return refuse(tostring(trouble)) end
  local given = parsed.words[1]
  if given ~= nil then
    return refuse("takes no words, given " .. bare.shown(given))
  end
  local none: {string} = {}
  local listeners: mut {Net.Address} = {}
  for _, word in ipairs(parsed.all["--listen"] or none) do
    local address = listen_address(word)
    if address == nil then
      return refuse("--listen takes [host:]port, a numeric IPv4 host or an IPv6 one in brackets, given " .. bare.shown(word))
    end
    listeners[#listeners + 1] = address
  end
  for _, path in ipairs(parsed.all["--socket"] or none) do
    if path == "" then return refuse("--socket takes a file's path, given " .. bare.shown(path)) end
    listeners[#listeners + 1] = Net.unix(path)
  end
  if parsed.set["--stdio"] == true and #listeners > 0 then
    return refuse("--stdio serves one editor, and takes no --listen or --socket")
  end
  local root, root_trouble = Fs.absolute(".")
  if root == nil then
    complain(tostring(root_trouble))
    return bare.undone
  end
  if #listeners == 0 then
    local input = Stream.from_fd(0)
    local options: session.Options = { reenter = lsp.reentry(function(at: string, before_enter: function(): {string:string}?, string): integer?
      return reboot.recheck(argv, at, nil, before_enter)
    end, reboot.release_entry) }
    local resumed: session.State? = nil
    -- A tool that took the place of another serves the session that one handed over: one this session's own rebuild
    -- wrote, which a reboot's marker tells too, or one another run had rebuilt already, which none tells.
    local file = handoff.given()
    if file ~= nil or reboot.entered() then
      local state, why = handoff.take(fresh_tool.checkout() or root, file)
      if why ~= "" then
        complain(why)
        return bare.undone
      end
      if state ~= nil then resumed = session.handed(state, options) end
    end
    return session.serve(resumed or session.new(root, options), input, bare.out, polled_input(input))
  end
  for _, path in ipairs(parsed.all["--socket"] or none) do
    local taken = socket_taken(path)
    if taken ~= nil then
      complain(taken)
      return bare.undone
    end
  end
  --- Holds the tool to its checkout, replacing this process where it is older.
  local function replace(words: {string}, outdated: string)
    local home = fresh_tool.checkout()
    if home == nil then return end
    local _ = reboot.recheck(words, home, nil, function(): {string:string}?, string
      return handoff.listening(outdated), ""
    end)
  end
  -- Checked as the tool started, but for one that took the place of a listener ([`handoff.listener`]): a process a reboot
  -- entered rebuilds no more until it has been ([`reboot.release_entry`]).
  local replaced_for = handoff.listener()
  if replaced_for ~= nil then replace(argv, replaced_for) end
  reboot.release_entry()
  return lsp.listening(root, listeners, {
    outdated = function(): string?
      local home = fresh_tool.checkout()
      if home == nil then return nil end
      return reboot.outdated(home)
    end,
    replace = replace,
  }, replaced_for)
end

return lsp
