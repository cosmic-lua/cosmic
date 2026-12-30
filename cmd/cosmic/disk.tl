--- The `disk` verb: a volume as a disk at a socket ([`./internal/cosmic/disk_server.tl`]).

local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local Stream = require("cosmic.stream")
local Verb = require("cmd.cosmic.help.disk")
local Volume = require("cosmic.volume")
local Wasm = require("internal.cosmic.wasm")
local bare = require("internal.build.bare")
local disk_server = require("internal.cosmic.disk_server")
local verb_spec = require("cmd.cosmic.verb_spec")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
end

--- Returns where `address` is, as `cosmic disk` prints it: a path, or `127.0.0.1:PORT`.
local function shown(address: Net.Address): string
  if address.kind == "tcp" then
    return (address.host or "127.0.0.1") .. ":" .. tostring(address.port or 0)
  end
  return address.path or ""
end

local function run(read: verb_spec.Read): integer
  local refuse = Flags.refuser(Verb, "cosmic disk", bare.complainer("disk", bare.err))
  local file, socket, more = read.line.words[1], read.line.words[2], read.line.words[3]
  if file == nil then return refuse("needs the file of a volume") end
  if more ~= nil then
    return refuse("takes a file and a socket, given also " .. bare.shown(more))
  end
  local function undone(why: Failure): integer
    bare.err("cosmic: disk: " .. bare.escape(why.message, { strict_utf8 = true }))
    return bare.undone
  end
  local volume_opened, unopened = Volume.open(file)
  if volume_opened == nil then return undone(unopened) end
  local volume <close> = volume_opened
  -- A socket of its own is in a folder of its own, which goes with it.
  local folder: string? = nil
  local address = Net.tcp("127.0.0.1", 0)
  if socket ~= nil then
    address = Net.unix(socket)
  elseif not Wasm.here then
    local made, unmade = Fs.mkdtemp("cosmic-disk-")
    if made == nil then return undone(unmade) end
    folder = made
    address = Net.unix(made .. "/disk.sock")
  end
  local listener, unlistened = Net.listen(address, { mode = 0x180, stale = if socket ~= nil then "replace" else "refuse" end })
  if listener == nil then
    if folder ~= nil then local _, _ = Fs.remove_tree(folder) end
    return undone(unlistened)
  end
  local told, untold = Fs.stdout:write(shown(listener.address) .. "\n")
  local guard <close> = assert(Signal.guard())
  if told ~= nil then
    Poll.run(function()
      local served <close> = disk_server.serve(volume.files, listener)
      -- Whoever started this one keeps its input open while the disk is wanted.
      local input = Poll.spawn(function()
        local from = Stream.from_fd(0)
        while true do
          -- A read that waits would stop the server too.
          if Poll.readable(0) == nil then return end
          local got = from:read()
          if got == nil or got == false then return end
        end
      end)
      local signalled = Poll.spawn(function()
        if guard:wait() ~= nil then input:cancel() end
      end)
      local _, _ = input:join()
      signalled:cancel()
      assert(not served.closed)
    end)
  end
  local _, _ = listener:close()
  if folder ~= nil then local _, _ = Fs.remove_tree(folder) end
  if socket ~= nil then local _, _ = Fs.remove(socket) end
  if told == nil then return undone(untold) end
  return 0
end

verb.spec = {
  name = "disk",
  parsed = run,
  bare = true,
  exits = "`disk` prints where it listens and serves until its input ends or a signal arrives; it exits 0 then, 5 when the volume or the socket cannot be opened, and 2 for a command line it refuses.",
  passthrough = "it serves until its input ends, and what it serves is read by another program (cmd/cosmic/disk_tool_test.tl)",
  guide = "none: `cosmic machine --disk` starts it, and doc/guides/disk.md describes its protocol",
  tests = { "cmd.cosmic.disk_tool_test", "internal.cosmic.disk_server_test" },
}

return verb
