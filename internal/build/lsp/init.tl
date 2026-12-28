--- `cosmic lsp` is a Language Server Protocol server for Teal. It shows in an editor what `cosmic fix` and
--- `cosmic test` would refuse as you type.
---
--- It serves one editor over standard input and output. With `--listen [host:]port` or `--socket <path>`, it serves
--- each connecting editor in its own session ([`internal.build.lsp.session`]) until SIGHUP, SIGINT or SIGTERM.
--- Messages use JSON-RPC 2.0 framed by a `Content-Length` header, as defined by the protocol's base layer
--- ([`internal.build.lsp.protocol`]). Each session checks a document the same way a build does
--- ([`internal.build.lsp.check`]), reading the project's modules from the working database that the build stages
--- ([`internal.build.lsp.source`]).
---
--- Over standard input and output, it exits 0 after `shutdown` followed by `exit` or end of stream. It exits 1 on
--- `exit` or end of stream without `shutdown`, or if the stream breaks. A listener exits 0 when SIGHUP, SIGINT or
--- SIGTERM stops it, closing all open connections. It exits 5 if it cannot listen, including when a socket file
--- already exists at its path: a socket left by a crashed listener looks the same as one held by a live listener with
--- a full backlog, so it is left for you to remove. If it refuses the command line, it exits 2.
---
--- Its `spec` ([`cmd/cosmic/lsp.tl`]) sets `bare`, `fresh` and `reads`:
---
--- - `bare`: standard output carries the protocol.
--- - `fresh`: a tool older than the tree (or in a project, older than the checkout it was built from:
---   [`reboot.stale_exit`]) rebuilds itself first, as `docs` does.
--- - `reads`: if another run holds that tree's working database or rebuild lock, it starts immediately without
---   rebuilding.
---
--- If that leaves the tool unchecked in cosmic's own tree, it stages nothing for the session ([`reboot.unchecked`])
--- until it checks the tool against the tree again; a project is staged by the tool as it is. Over standard input and
--- output, it checks the tool against the tree before each message that stages a tree. If the tool is older than the
--- tree and no run holds the locks, the rebuilt tool replaces it in place and continues serving the same editor and
--- open documents ([`internal.build.lsp.handoff`]).
---
--- A listener checks before such a message from any editor ([`reboot.outdated`]), against only the checkout the tool
--- was built from. If the tool is older, it ends every connection and the rebuilt tool takes its place at the same
--- addresses. If the rebuild fails, the listener resumes listening itself ([`lsp.listening`]). Editors reconnect and
--- reopen their documents. Error messages go to standard error as `cosmic: lsp: ...`.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Ip = require("cosmic.net.ip")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local bare = require("internal.build.bare")
local fresh_tool = require("internal.build.fresh_tool")
local handoff = require("internal.build.lsp.handoff")
local reboot = require("internal.build.reboot")
local protocol = require("internal.build.lsp.protocol")
local session = require("internal.build.lsp.session")

local record lsp
  --- Serves until its editor, or a signal, ends it ([`cmd/cosmic/lsp.tl`] reads the command line).
  serve: function(listeners: {Net.Address}, argv: {string}): integer
  --- Returns the callback a session uses to check its tool against the tree (see [`lsp.reentry`]).
  reentry: function(recheck: function(root: string, before_enter: function(): {string:string}?, string): integer?,
    release: function(), seen?: fresh_tool.Seen): function(root: string, state: function(): handoff.Session): integer?

  --- Hooks a listener uses to check and replace its tool against the checkout it was built from. Tests can substitute
  --- their own.
  record Holding
    --- Returns a digest of the files the tool is older than, or nil if it is current or cannot be determined
    --- ([`reboot.outdated`]).
    outdated: function(): string?
    --- Replaces the process with the rebuilt tool running `argv`, passing the `outdated` digest it is being replaced
    --- for. Returns only if replacement fails, after reporting why ([`reboot.recheck`]).
    replace: function(argv: {string}, outdated: string)
  end

  --- Listens at `listeners` until a signal and returns the exit status ([`lsp.listening`] says how it starts again).
  listening: function(root: string, listeners: {Net.Address}, holding: lsp.Holding, replaced_for?: string): integer
end

--- Returns `address` in human-readable form.
local function named(address: Net.Address): string
  if address.kind == "unix" then return address.path or "" end
  return Ip.authority(address.host or "", address.port)
end

--- Returns a [`protocol.Poll`] that reads available input from standard input through `reader` without blocking.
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

--- Returns a [`protocol.Poll`] that reads available data from `conn` without blocking.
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
  --- The listen addresses once bound, including the port the system chose for any port 0.
  mut addresses?: {Net.Address}
  --- Set if an address was in use and nothing was reported.
  mut taken?: string
  --- Set when stopping to replace the tool: the digest of files the tool is older than ([`lsp.Holding`]'s
  --- `outdated`).
  mut outdated?: string
end

--- The outdated digest a listener stopped for without being replaced, and the monotonic timestamp of that attempt.
local record Tried
  digest: string
  at_ns: integer
end

--- Wait time before an unreplaced listener retries replacing its tool while the checkout is unchanged. The failure
--- may be outside the checkout, and each attempt closes every connection.
local RETRY_NS <const> = Clock.seconds(120)

--- Time a connection has to finish after the server stops and closes it. A session running a check finishes the check
--- first.
local GRACE_NS <const> = Clock.seconds(5)

--- How long a restarting listener waits for its previous addresses to become available. On macOS, closed connections
--- hold the port for 30 s (TIME_WAIT), or longer if an editor does not close its end, and [`Net.listen`] will not
--- bind such a port there. A signal during this wait ends the process, as it does during a tool rebuild.
local AGAIN_NS <const> = Clock.seconds(70)

--- How long it waits between two tries.
local TRY_NS <const> = Clock.ms(200)

--- Serves each connecting editor on `listeners` in its own session under `root`. Stops on SIGHUP, SIGINT or SIGTERM,
--- or when a message that stages the tree finds the tool `outdated`. Returns the exit code and the final `open`
--- state.
local function listen(root: string, listeners: {Net.Address}, outdated: function(): string?): (integer, Open)
  local open: Open = { conns = {}, stopping = false }
  --- Stops the server if the tool is outdated. The message is still handled, though its replies have no connection.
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
        -- When stopping closes a connection, its session ends without reporting an error.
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
        if not Net.loopback(address) then
          bare.err("cosmic: lsp: warning: " .. named(address) .. " is reachable from outside this " ..
              "host; any client can read files below the root it names without " ..
              "authentication")
        end
      end
    end,
    -- An editor holds its connection open and idle while running. Stopping closes every connection so sessions can
    -- end.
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
    if sys.errno_name(trouble.errno) == "EADDRINUSE" then
      open.taken = tostring(trouble)
    else
      bare.err("cosmic: lsp: " .. tostring(trouble))
    end
    return bare.undone, open
  end
  return bare.ok, open
end

--- Serves editors at `listeners` until a signal and returns the exit code.
---
--- If `holding` reports that the tool is older than its checkout, the server stops and closes every connection before
--- rebuilding and replacing the tool. That way, the rebuild runs outside any session task and the socket files are
--- removed for the successor to recreate. The successor receives the bound addresses, including any port the system
--- chose.
---
--- If the process is not replaced, it resumes listening on those addresses and waits [`RETRY_NS`] before retrying for
--- the same files. Nothing holds the addresses during a rebuild; if an address is still in use after [`AGAIN_NS`]
--- (for example, taken by another program), the listener exits as unable to listen.
---
--- `replaced_for` is the digest of the files that triggered the previous replacement. If the rebuilt tool is still
--- older than those same files, it is not replaced for them again immediately.
function lsp.listening(root: string, listeners: {Net.Address}, holding: lsp.Holding, replaced_for?: string): integer
  local tried: Tried? = nil
  if replaced_for ~= nil then tried = { digest = replaced_for, at_ns = Clock.monotonic_ns() } end
  local at = listeners
  --- Deadline for retrying an address in use, set only if a listener was there before.
  local until_ns = if replaced_for ~= nil then Clock.monotonic_ns() + AGAIN_NS else 0 end
  local waiting = false
  while true do
    local code, left = listen(root, at, function(): string?
      local digest = holding.outdated()
      local last = tried
      if last ~= nil and last.digest == digest and Clock.monotonic_ns() - last.at_ns < RETRY_NS then
        return nil
      end
      return digest
    end)
    local taken, digest = left.taken, left.outdated
    if taken ~= nil and Clock.monotonic_ns() < until_ns then
      if not waiting then bare.err("cosmic: lsp: " .. taken .. ": waiting for it to be free") end
      waiting = true
      local _, _ = Clock.sleep(TRY_NS)
    elseif taken ~= nil then
      bare.err("cosmic: lsp: " .. taken)
      return code
    elseif digest == nil or code ~= bare.ok then
      return code
    else
      at = left.addresses or at
      local argv: mut {string} = { "lsp" }
      for _, address in ipairs(at) do
        argv[#argv + 1] = (if address.kind == "unix" then "--socket=" else "--listen=" end) .. named(address)
      end
      holding.replace(argv, digest)
      tried = { digest = digest, at_ns = Clock.monotonic_ns() }
      until_ns, waiting = Clock.monotonic_ns() + AGAIN_NS, false
    end
  end
end

--- Returns an error message if `path` is already a socket file, or nil if no socket file is there. An existing socket
--- file may belong to a live listener whose full backlog makes connect fail just as a socket with no listener does,
--- so it is never treated as left behind. Anything else at `path` is left for listen to refuse.
local function socket_taken(path: string): string?
  local st, _ = Fs.stat(path)
  if st == nil or st.kind ~= "socket" then return nil end
  return path .. " is a socket file already; remove it if no server is running there"
end

--- Returns the `reenter` callback for [`session.Options`], which holds a session's tool to the tree. `recheck` checks
--- the tool ([`reboot.recheck`]), and `release` lets this process rebuild again ([`reboot.release_entry`]). Nothing
--- is checked if no tool can be held to the editor's root ([`reboot.standing`]), such as a root that does not exist.
--- `recheck` receives a hook that runs after a rebuild succeeds and immediately before exec. The hook writes the
--- session for the successor under a fresh nonce ([`internal.build.lsp.handoff`]) and passes the file path in the
--- successor's environment, so a process that dies during the rebuild leaves no file behind. If the session cannot be
--- written, it is not handed over and the check fails. The handoff file is removed if the process is not replaced.
--- `release` is called after the first check returns, not before. A process entered by a reboot refuses to rebuild
--- again until then, so a tool that is still stale after a rebuild cannot replace itself in a loop on the handed-over
--- message and instead keeps serving with its own code. That check is the successor's first. It makes no check at
--- startup ([`cmd/cosmic/stale.tl`]). Tests pass `seen` to control how the check sees the running tool
--- ([`fresh_tool.Seen`]).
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

--- Serves editors at `listeners`, or the editor on standard input and output if `listeners` is empty, and returns the
--- exit code. `argv`, with `lsp` at slot 1, is the command line a rebuilt tool runs to replace this process.
function lsp.serve(listeners: {Net.Address}, argv: {string}): integer
  local complain = bare.complainer("lsp", bare.err)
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
    -- A tool that replaced another serves the handed-over session. The handoff may come from this session's own
    -- rebuild, which also sets a reboot marker, or from a tool another run had already rebuilt, which sets no reboot
    -- marker.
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
  for _, address in ipairs(listeners) do
    local taken = if address.kind == "unix" then socket_taken(address.path or "") else nil end
    if taken ~= nil then
      complain(taken)
      return bare.undone
    end
  end
  --- Holds the tool to its checkout, replacing this process if it is older.
  local function replace(words: {string}, outdated: string)
    local home = fresh_tool.checkout()
    if home == nil then return end
    local _ = reboot.recheck(words, home, nil, function(): {string:string}?, string
      return handoff.listening(outdated), ""
    end)
  end
  -- Already checked at startup, except for a process that replaced a listener ([`handoff.listener`]). A process
  -- entered by a reboot does not rebuild again until [`reboot.release_entry`] is called.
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
