--- Child program for cosmic/fs/srv_test.tl, built as a main with [`Fake.build`]: serves its files until its input ends, and
--- prints the port. With words, it first mounts the volume in the file of the first one at the second one.

local Fs = require("cosmic.fs")
local FsSrv = require("cosmic.fs.srv")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Volume = require("cosmic.volume")

local function serve()
  Poll.run(function()
    local server <close> = assert(FsSrv.listen(Net.tcp("127.0.0.1", 0)))
    assert(Fs.stdout:write(("%d\n"):format(server.address.port!)))
    -- Nothing is ever sent, so the first event is the end.
    local _, _ = Poll.wait(0, sys.POLLIN)
  end)
end

local function main(words: {string}): integer
  local file, directory = words[1], words[2]
  if file == nil or directory == nil then
    serve()
    return 0
  end
  local volume <close> = assert(Volume.open(file))
  assert(volume:mount(directory))
  serve()
  return 0
end

return main
