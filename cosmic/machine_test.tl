--- [`Machine.open`] in the process of the test. The command `cosmic machine` and its programs are in
--- cmd/cosmic/machine_tool_test.tl.

local Directory = require("cosmic.directory")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Machine = require("cosmic.machine")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local unix_socket = require("internal.build.unix_socket")

Test.policy{ loopback = { "127.0.0.1" } }

--- Gives the test a home of its own, where the keys and the folders of machines are.
local function at_home(tmp: string)
  for name, value in pairs({ HOME = tmp .. "/home", XDG_CONFIG_HOME = tmp .. "/home/.config", XDG_STATE_HOME = tmp .. "/home/.state" }) do
    assert(Env.set(name, value))
  end
  assert(Fs.mkdirs(tmp .. "/home"))
end

--- A program is its own machine: its files are on the disk, and its services at their names. The close gives back the variables, the directory
--- and the names, so the next machine in the process finds the same disk.
local function test_a_program_is_its_own_machine(tmp: string)
  unix_socket.skip_if_refused(tmp)
  at_home(tmp)
  assert(sys.chdir(tmp))
  local before = Env.all()
  Poll.run(function()
    for run = 1, 2 do
      do
        local machine <close> = assert(Machine.open({ disk = "disk.db", serve = if run == 2 then "all.sock" else nil end }))
        assert(#machine.missing == 0, if machine.missing[1] ~= nil then machine.missing[1]!.message else "" end)
        assert(sys.getcwd() == "/machine" and Env.get("HOME") == "/machine")
        assert(Env.get("https_proxy") ~= before["https_proxy"], "no proxy puts the keys in")
        assert((Fs.stat("runs") ~= nil) == (run == 2), "the files of the first machine")
        assert(Fs.write("runs", tostring(run)))
        do
          -- This process has folders and no sockets there if it serves all files.
          local at, part = "/dev/machine/disk", ""
          if run == 2 then at, part = tmp .. "/all.sock", "/machine" end
          local _ <close> = assert(Directory.mount(tmp .. "/other", Net.unix(at)))
          assert(assert(Fs.read(tmp .. "/other" .. part .. "/runs")) == tostring(run))
        end
        assert(Service.sockets() == "/dev/machine/srv")
      end
      for name, value in pairs(before) do
        assert(Env.get(name) == value, name)
      end
      for name in pairs(Env.all()) do
        assert(before[name] ~= nil, name .. " stays")
      end
      assert(sys.getcwd() == assert(Fs.absolute(tmp)))
      for _, path in ipairs({ "/machine", "/dev/machine", "/machine-host", tmp .. "/all.sock" }) do
        assert(Fs.stat(path) == nil, path .. " stays")
      end
    end
  end)
end

--- A machine with a name has a folder for its disk, its keys and its services, and the caller can choose another disk.
local function test_a_name_gives_a_machine_a_folder(tmp: string)
  unix_socket.skip_if_refused(tmp)
  at_home(tmp)
  local own = tmp .. "/home/.state/cosmic/machines/lab"
  Poll.run(function()
    for disk, file in pairs({ [""] = own .. "/disk.db", [tmp .. "/other.db"] = tmp .. "/other.db" }) do
      local machine <close> = assert(Machine.open({ name = "lab", disk = if disk ~= "" then disk else nil end }))
      assert(#machine.missing == 0)
      assert(Env.get("XDG_CONFIG_HOME") == nil)
      assert(Fs.stat(file) ~= nil and Fs.stat(own .. "/keys.db") ~= nil and Fs.stat(own .. "/dev/prog") ~= nil)
    end
    assert(Fs.stat(own .. "/disk.db") ~= nil, "a close removed the folder of a machine with a name")
  end)
end

--- A machine that cannot start takes no disk and no variable from the one that runs, nor its services unless it had its own there. In a machine, one
--- with keys of its own does not use the other's.
local function test_a_second_machine_does_not_change_the_first(tmp: string)
  unix_socket.skip_if_refused(tmp)
  at_home(tmp)
  Poll.run(function()
    local first <close> = assert(Machine.open({ disk = tmp .. "/a.db" }))
    for _, options in ipairs({ { name = "two" }, { disk = tmp .. "/none/b.db" }, { keys = tmp } }) do
      local given: Machine.Options = options
      assert(Machine.open(given) == nil)
      assert(Env.get("HOME") == "/machine" and sys.getcwd() == "/machine")
      if given.keys == nil then assert(Fs.stat("/dev/machine/prog") ~= nil) end
    end
    assert(first.missing[1] == nil)
  end)
end

--- A machine with no folder for its sockets starts and says what it lacks, but not if it was given keys.
local function test_a_machine_without_sockets(tmp: string)
  at_home(tmp)
  assert(Env.set("TMPDIR", tmp .. "/none"))
  Poll.run(function()
    do
      local machine <close> = assert(Machine.open({ address = nil }))
      assert(machine.missing[1]!.message:find("no /dev/machine: ", 1, true) == 1, machine.missing[1]!.message)
    end
    assert(Machine.open({ keys = tmp .. "/keys.db" }) == nil)
  end)
end

--- A machine that cannot start leaves nothing open and nothing changed.
local function test_a_machine_that_fails_leaves_nothing(tmp: string)
  unix_socket.skip_if_refused(tmp)
  at_home(tmp)
  local before = sys.getcwd()
  Poll.run(function()
    for _, case in ipairs({
        { options = { disk = tmp .. "/a.db", address = "tcp://127.0.0.1:1" }, why = "one disk" },
        { options = { name = "a/b" }, why = "has no /" },
        { options = { disk = tmp .. "/none/a.db" }, why = "no such file" },
        { options = { name = "lab", disk = tmp .. "/none/a.db" }, why = "no such file" },
        { options = { disk = tmp .. "/a.db", serve = tmp .. "/none/all.sock" }, why = "all.sock" },
        { options = { disk = tmp .. "/a.db", keys = tmp }, why = "the keys" },
    }) do
      local options: Machine.Options = case.options
      local machine, why = Machine.open(options)
      assert(machine == nil, "it started: " .. case.why)
      assert(why.message:find(case.why, 1, true) ~= nil, why.message)
      assert(Env.get("HOME") == tmp .. "/home" and sys.getcwd() == before)
      for _, path in ipairs({ "/machine", "/dev/machine", "/machine-host" }) do
        assert(Fs.stat(path) == nil, path .. " stays after: " .. case.why)
      end
    end
    -- A wrong key raises, before and after the disk is there.
    for _, options in ipairs({ { disk = tmp .. "/b.db", disk_key = "short" }, { disk = tmp .. "/a.db", keys = tmp .. "/k.db", keys_key = "short" } }) do
      local given: Machine.Options = options
      local _ = Test.raises(function() local _, _ = Machine.open(given) end, "32")
      assert(Env.get("HOME") == tmp .. "/home" and sys.getcwd() == before)
      assert(Fs.stat("/machine") == nil and Fs.stat("/dev/machine") == nil and Fs.stat("/machine-host") == nil)
    end
    local after = assert(Machine.open({ disk = tmp .. "/a.db" }))
    assert(after.missing[1] == nil)
    assert(after:close() and after:close())
  end)
end
