--- `cosmic sandbox --tailnet-node DIR`: the tailnet node of one run, which
--- the program's tailnet `--connect` targets go through
--- ([`Child.Options`]'s `tailnet`). The node, its keys and its sign-in stay
--- in this process; the program is given none of them.

local type Child = require("cosmic.child")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local type TsNode = require("cosmic.tailscale.node")
local Tailnet = require("cosmic.tailnet")
local shared = require("cmd.cosmic.tailnet_run")
local sys = require("cosmic.sys")

local record sandbox_node
  --- What a run needs of a node: [`Tailnet.Node`], or a test's.
  interface Joining is TsNode.Dialer
    up: function(Joining, timeout_ns?: integer): (true) | (nil, Failure)
    close: function(Joining)
  end
  --- Called with the reason when the node fails to connect to a program target.
  type Failed = function(host: string, port: integer, failure: Failure)
  --- Creates an unjoined node using `state` as its state directory and writes its log lines to `say`.
  type Make = function(state: string, say: function(line: string)): Joining
  --- One run through a node.
  record Options
    --- The directory for the node's keys, created if missing.
    state: string
    --- Every path granted to the program, including paths from profiles.
    granted: {string}
    --- Called with node status lines, including its sign-in URL.
    say: function(line: string)
    --- Runs the program in a task once the node is up. `failed` is called for each connection the node fails to make
    --- ([`Child.Options`]'s `route_failed`), with the reason.
    run: function(node: TsNode.Dialer, failed: Failed): (Child.Result?, string)
    --- Whether to hold node lines while the program runs and report them after the program ends, because the program
    --- uses the terminal in the meantime.
    late: boolean
    --- Returns the signal caught by the caller's guard, or 0 for none. A signal caught before this node's guard opens
    --- prevents the start.
    ended?: function(): integer
    --- Stands in for a test's node.
    make?: Make
  end
end

--- The maximum number of lines kept to report after the run.
local KEPT <const> = 100

--- Maximum number of failed-connection lines to report. The program controls how many connections it attempts and
--- must not crowd out the node's own messages.
local FAILURES <const> = 20

local function standard_make(state: string, say: function(line: string)): sandbox_node.Joining
  return Tailnet.new{
    hostname = "cosmic-sandbox", state = state, log = say, stored_key = shared.stored_key,
    on_login_url = function(url: string) say("to sign the tailnet node in, visit " .. url) end,
  }
end

--- Returns the first path in `granted` that would expose the node's keys to the program: a path at, above or beneath
--- `state` after resolving real paths. Returns nil if none does.
local function shows(state: string, granted: {string}): string?
  for _, path in ipairs(granted) do
    local real, _ = sys.realpath(path)
    if real ~= nil and (real == state or Fs.within(state, real) or Fs.within(real, state)) then
      return path
    end
  end
  return nil
end

--- Returns a callback that reports failed connections through `say`. It reports each host and reason once, regardless
--- of port, up to [`FAILURES`] lines.
local function failures(say: function(line: string)): sandbox_node.Failed
  local said: mut {string: boolean} = {}
  local count = 0
  return function(host: string, port: integer, failure: Failure)
    if count > FAILURES then return end
    -- The program chose the host.
    local why = tostring(failure)
    local line = ("the tailnet node made no connection to %s port %d: %s"):format(host, port, why):gsub("[%c\127-\255]", "?")
    local key = host .. " " .. why
    if said[key] == true then return end
    said[key] = true
    count = count + 1
    say(if count > FAILURES then "more failed connections from the tailnet node are omitted" else line end)
  end
end

--- Joins the tailnet as the node whose keys are in `state`, runs `run`, and leaves the tailnet. Returns what `run`
--- returned, or nil and a reason if the node could not start. Waiting for interactive sign-in has no timeout; a
--- signal ends the wait and returns a result with that `signal`, without running the program.
function sandbox_node.with(opts: sandbox_node.Options): Child.Result?, string
  local refused = "the tailnet node of " .. opts.state .. ": "
  local lock, taken = shared.lock(opts.state)
  if lock == nil then
    return nil, refused .. (if shared.taken(taken) then "another process runs it: end that first, or give another directory"
      else tostring(taken) end)
  end
  local _unlock <close> = Defer.new(function() local _, _ = sys.close(lock) end)
  local real, unreal = sys.realpath(opts.state)
  if real == nil then return nil, refused .. unreal end
  -- Checked before sign-in (which waits on a person) and again afterward, because a path may be created or a link
  -- moved in the meantime.
  local function shown(): string?
    local path = shows(real, opts.granted)
    if path == nil then return nil end
    return refused .. "the grant of " .. path .. " would show the program its keys: give a directory no grant reaches"
  end
  local early = shown()
  if early ~= nil then return nil, early end
  local held, unheld = Signal.guard()
  if held == nil then return nil, refused .. tostring(unheld) end
  local guard <close> = held
  local early_signal = if opts.ended ~= nil then opts.ended() else 0 end
  if early_signal ~= 0 then
    return { signal = early_signal, ok = false, timed_out = false, captured = {}, truncated = false }, ""
  end
  local kept: mut {string} = {}
  local dropped = 0
  local _saying <close> = Defer.new(function()
    for _, line in ipairs(kept) do
      opts.say(line)
    end
    if dropped > 0 then
      opts.say("lines of the tailnet node left out here: " .. tostring(dropped))
    end
  end)
  local up = false
  local result: Child.Result? = nil
  local why = ""
  -- Pass `always` for messages that are already bounded and need no limit here.
  local function say(line: string, always?: boolean)
    if up and opts.late then
      if always == true or #kept < KEPT then
        kept[#kept + 1] = line
      else
        dropped = dropped + 1
      end
    else
      opts.say(line)
    end
  end
  Poll.within(function()
    local node = (opts.make or standard_make)(real, function(line: string) say(line) end)
    local _closing <close> = Defer.new(function() node:close() end)
    -- Why the node is not up; "" once it is.
    local unjoined = "cancelled"
    local joining = Poll.spawn(function()
      local joined, trouble = node:up()
      unjoined = if joined == nil then tostring(trouble) else "" end
    end)
    local watching = Poll.spawn(function()
      local signal, _ = guard:wait()
      if signal ~= nil then joining:cancel() end
    end)
    local _, _ = joining:join()
    watching:cancel()
    local _, _ = watching:join()
    -- The run passes signals to the program by a guard of its own.
    local signal, unreleased = guard:release()
    if signal == nil then
      why = refused .. tostring(unreleased)
    elseif signal ~= 0 then
      result = { signal = signal, ok = false, timed_out = false, captured = {}, truncated = false }
    elseif unjoined ~= "" then
      why = refused .. unjoined
    else
      local late = shown()
      if late ~= nil then
        why = late
      else
        up = true
        result, why = opts.run(node, failures(function(line: string) say(line, true) end))
      end
    end
  end)
  local ended = result
  if ended == nil then return nil, why end
  return ended, ""
end

return sandbox_node
