--- Holds that `ps` and `kill` use the programs of `/prog` if the shell has it, and those of the system if not.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Service = require("cosmic.service")
local Session = require("internal.shell.session")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Failure = require("cosmic.failure")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, loopback = { "127.0.0.1" } }

--- Returns what the shell prints for `line` in `dir`, both streams, and its status.
local function sh(dir: string, line: string): string
  local out: mut {string} = {}
  local printed <const> = Flow.output(function(more: string): (true) | (nil, Failure)
    out[#out + 1] = more
    return true
  end)
  local shell = Session.new({
    name = "sh", args = {}, interactive = false, options = {}, builtins = nil,
    apart = {
      cwd = dir, vars = { PATH = "/bin" },
      fds = { [0] = Flow.reader(Flow.text("")), [1] = Flow.writer(printed), [2] = Flow.writer(printed) },
    },
  })
  local status = shell:finish(function(): integer return shell:source(line) end)
  return table.concat(out) .. tostring(status)
end

local function same(got: string, wants: string)
  assert(got == wants, got)
end

--- The programs of another computer: 7 leads the group of 8. Each line that `ctl` of one gets is added to `told`.
local function far(told: mut {string}): Service.At
  local STATUS <const>: {string: string} = {
    ["7"] = '{"pid":7,"parent":1,"group":7,"state":"running","user":"ann","name":"edit","words":["edit","a\\nb"]}',
    ["8"] = '{"pid":8,"parent":7,"group":7,"state":"running","name":"kworker","words":[]}',
  }
  return Service.folder({ README = Service.readme("The programs.\n"), resume = Service.folder({}) }, {
    names = function(): {string} return { "8", "7", "9" } end,
    find = function(name: string): Service.At?
      local status = STATUS[name]
      if status == nil then return nil end
      return Service.folder({
        status = Service.file({ read = function(): string return status end }),
        ctl = Service.file({
          read = function(): string return name end,
          write = function(text: string): true
            told[#told + 1] = name .. " " .. text
            return true
          end,
        }),
      })
    end,
  })
end

local function test_the_programs_of_prog(tmp: string)
  Poll.run(function()
    local told: mut {string} = {}
    local files <close> = assert(Directory.listen(Net.tcp("127.0.0.1", 0), far(told)))
    local mount = "mount tcp://127.0.0.1:" .. tostring(files.server!.listener.address.port) .. " /prog; "
    -- 9 has ended since the listing.
    same(sh(tmp, mount .. "ps"), "  PID USER     COMMAND\n    7 ann      edit a b\n    8 -        [kworker]\n0")
    same(sh(tmp, mount .. "kill 7; kill -9 8; kill -s HUP -- -7; kill 9; kill -- -9"),
      "kill: 9: No such process\nkill: -9: No such process\n1")
    same(table.concat(told), "7 signal 15\n8 signal 9\n7 signalgrp 1\n")
    -- This process is not the far one of its number.
    same(sh(tmp, mount .. "kill -0 $$; kill -0 0; kill -0 -- -" .. tostring(assert(sys.getpgid(0)))), "0")
    same(table.concat(told), "7 signal 15\n8 signal 9\n7 signalgrp 1\n")
  end)
end

--- Returns what the shell prints for `line` with files at `/prog` whose server ends once they are asked for.
local function ending(tmp: string, line: string): string
  local served: Directory.Served? = nil
  local function ends(): ({string}) | (nil, Failure)
    Poll.spawn(function() served!:close() end)
    local _, _ = Clock.sleep(Clock.ms(20))
    return nil, Failure.new("it ends")
  end
  local made = assert(Directory.listen(Net.tcp("127.0.0.1", 0), function(path: string): Directory.File?
    if path ~= "" then local _, _ = ends() end
    return { names = ends }
  end))
  served = made
  local _ <close> = made
  return sh(tmp, "mount tcp://127.0.0.1:" .. tostring(made.server!.listener.address.port) .. " /prog; " .. line)
end

--- Without `/prog` they reach the programs of the system. With one that does not answer they reach none, as the number of a program
--- there can be that of another one here.
local function test_the_programs_of_the_system(tmp: string)
  Poll.run(function()
    local argv, env, fds = Proc.relaunch_command({ "sh", "-c", "sleep 600" })
    assert(argv ~= nil, tostring(env))
    local child <close> = assert(Child.start(argv, { env = env, fds = fds, cwd = tmp, timeout_ns = Clock.seconds(60) }))
    local pid = tostring(child.pid)
    local listed = sh(tmp, "ps")
    assert(listed:find("\n *" .. tostring(sys.getpid()) .. " ") ~= nil and listed:find("\n *" .. pid .. " ") ~= nil, listed)
    -- Another directory at `/prog` has no programs.
    assert(Fs.mkdirs(tmp .. "/own"))
    same(sh(tmp, "bind own /prog; ps | grep -c '^ *" .. pid .. " '; kill -0 " .. pid), "1\n0")
    local lost = ending(tmp, "ps; kill " .. pid)
    assert(lost:find("^ps: the processes cannot be listed: .*\nkill: " .. pid .. ": .*\n1$") ~= nil, lost)
    assert(not assert(child:try_wait()).finished)
    -- This process need not lead its group, and then there is no group of its number.
    local own = ending(tmp, "kill -0 -- -$$")
    assert(own == "0" or own:find(": No such process\n1$") ~= nil, own)
    same(sh(tmp, "kill " .. pid), "0")
    assert(assert(child:wait()).signal == 15)
  end)
end
