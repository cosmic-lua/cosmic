--- The program that [`cosmic/net/srv_test.tl`] starts to have a `/net` of another process: it serves one at the Unix socket of its
--- first word, without `socket`, as a program on another computer, until its input ends.

local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local NetSrv = require("cosmic.net.srv")
local Poll = require("cosmic.poll")
local Router = require("cosmic.net.router")

local function main(words: {string}): integer
  Poll.run(function()
    local tree = NetSrv.tree(Router.new({}))
    local _files <close> = assert(Directory.listen(Net.unix(words[1]!), function(path: string, user: string): Directory.File?
      if path:find("/socket$") ~= nil then return nil end
      return tree(path, user)
    end))
    print("serves")
    assert(Fs.stdout:sync())
    assert(Poll.readable(0, Clock.seconds(30)))
  end)
  return 0
end

return main
