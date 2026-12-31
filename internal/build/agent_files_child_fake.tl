--- The child of cosmic/agent/files_test.tl, a main for [`Fake.build`]: a machine that has the conversations of the database
--- of the first word at the second, answered by the service at the socket of the third. "ask" begins a conversation, and
--- prints its id and each piece of the answer. "read" waits until the only conversation is done, and prints its body.

local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Files = require("cosmic.agent.files")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Sessions = require("cosmic.agent.sessions")
local sys = require("cosmic.sys")
local _ = require("cosmic.volume")

local function main(words: {string}): integer
  local file, at, socket, verb = words[1] or "", words[2] or "", words[3] or "", words[4] or ""
  Poll.run(function()
    local mount <close> = assert(Directory.mount(at .. "-service", Net.unix(socket)))
    local agents <close> = assert(Files.open({ db = assert(Sessions.open(file)), cwd = "/", service = function(_: string): string
      return at .. "-service"
    end }))
    local served <close> = assert(Directory.serve(at, agents.at))
    assert(not mount.closed and not served.closed)
    if verb == "ask" then
      local ctl = assert(sys.open(at .. "/new/ctl", sys.O_RDWR))
      assert(sys.write(ctl, "model echo\n"))
      local id = assert(assert(sys.read(ctl, 100)):match("^id (%w+)"))
      assert(sys.close(ctl))
      print(id)
      assert(Fs.write(at .. "/" .. id .. "/cons", "tell me"))
      local cons <close> = assert(Fs.open_read(at .. "/" .. id .. "/cons"))
      while true do
        local piece, _ = cons:read(100)
        if not (piece is string) then break end
        print(piece)
        assert(Fs.stdout:sync())
      end
    else
      local id = assert(assert(Fs.read(at .. "/index")):match('"id":"(%w+)"'))
      while Fs.read(at .. "/" .. id .. "/status") ~= '{"state":"idle","waiting":0}\n' do
        assert(Clock.sleep(Clock.ms(5)))
      end
      print(id)
      print(assert(Fs.read(at .. "/" .. id .. "/body")))
    end
  end)
  return 0
end

return main
