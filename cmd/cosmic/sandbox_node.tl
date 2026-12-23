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
  --- Told why the node made no connection to a target of the program's.
  type Failed = function(host: string, port: integer, failure: Failure)
  --- Makes the node whose state is the directory it is given, not joined
  --- yet, its lines told to the function.
  type Make = function(state: string, say: function(line: string)): Joining
  --- One run through a node.
  record Options
    --- The directory of the node's keys, made where it is missing.
    state: string
    --- Every path the program is granted, a profile's too.
    granted: {string}
    --- Told what the node does, its sign-in URL too.
    say: function(line: string)
    --- Runs the program, in a task, once the node is up. `failed` is told
    --- of each connection the node did not make ([`Child.Options`]'s
    --- `route_failed`), and says why.
    run: function(node: TsNode.Dialer, failed: Failed): (Child.Result?, string)
    --- Whether what the node does while the program runs is said once it
    --- has ended, as the terminal is the program's meanwhile.
    late: boolean
    --- The signal a guard of the caller's has caught, 0 for none: one that
    --- came before this node's own guard opened starts nothing.
    ended?: function(): integer
    --- Stands in for a test's node.
    make?: Make
  end
end

--- The most lines kept to be said after the run.
local KEPT <const> = 100

--- The most lines that say why the node made no connection: the program
--- chooses how many it asks for, and may not crowd out the node's own.
local FAILURES <const> = 20

local function standard_make(state: string, say: function(line: string)): sandbox_node.Joining
  return Tailnet.new{
    hostname = "cosmic-sandbox", state = state, log = say,
    on_login_url = function(url: string) say("to sign the tailnet node in, visit " .. url) end,
  }
end

--- The first of `granted` that would show the program the node's keys: a
--- path at, above or beneath `state`, each by its real path. Nil for none.
local function shows(state: string, granted: {string}): string?
  for _, path in ipairs(granted) do
    local real, _ = sys.realpath(path)
    if real ~= nil and (real == state or Fs.within(state, real) or Fs.within(real, state)) then
      return path
    end
  end
  return nil
end

--- Says by `say` why each connection was not made: a host's reason once,
--- whatever the port, and at most [`FAILURES`] lines.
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
    say(if count > FAILURES then "more connections the tailnet node did not make are left out here" else line end)
  end
end

--- Joins the tailnet as the node whose keys are in `state`, runs `run`,
--- and leaves the tailnet: what `run` returned, or nil and why there was no
--- node. The wait for a person to sign the node in has no end but a
--- signal's, which is then the result's `signal`: nothing ran.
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
  -- Asked before the sign-in, which a person waits for, and again after it:
  -- a path may be made, or a link moved, meanwhile.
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
  -- `always` for a line that is few enough to need no limit here.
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
