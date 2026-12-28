--- The `machine` verb: [`cosmic.machine`] on the standard streams.

local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Machine = require("cosmic.machine")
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
  -- On Linux a program of this user could otherwise open standard input by /proc, and take a key that the client sends.
  local _, _ = sys.dumpable(0)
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
  exits = "`machine` writes its events to standard output and exits 0 when its input ends, 5 when that fails, and 2 for a command line it refuses.",
  passthrough = "it serves until its client's stream ends, and its events are those of the programs it runs",
  guide = "none: a user interface starts it, not a person",
  tests = { "cmd.cosmic.machine_tool_test", "cmd.cosmic.machine_keys_tool_test" },
}

return verb
