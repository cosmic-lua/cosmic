--- The commands of a computer as files ([`cosmic.child.srv`]).

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Commands = require("cosmic.child.srv")
local Directory = require("cosmic.directory")
local Entries = require("cosmic.service.entries")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

--- The commands are cosmic's own shell.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, loopback = { "127.0.0.1" } }

--- A command that goes on for longer than any test, and reads nothing.
local SLEEP <const> = 'exec ["cosmic", "sh", "-c", "sleep 600"]'

--- Opens `path`, whose reads do not stop the other tasks.
local function open(path: string, flags: integer): integer
  local fd, why = sys.open(path, flags)
  assert(fd ~= nil, path .. ": " .. tostring(why))
  return fd!
end

local function close(fd: integer) assert(sys.close(fd)) end

--- Closes a `ctl` that has refused a write. Its close says so too.
local function drop(ctl: integer)
  local closed, _ = sys.close(ctl)
  assert(not closed)
end

local function all_of(fd: integer): string
  return assert(Stream.read_all(Stream.from_fd(fd)))
end

--- Runs `does` with the commands at a path.
local function served(tmp: string, does: function(cmd: string))
  local cmd = tmp .. "/cmd"
  Poll.run(function()
    -- Not every sandbox of a test lets it have a Unix socket.
    local files <close> = assert(Directory.listen(Net.tcp("127.0.0.1", 0), Commands.open()))
    local address = files.server!.listener.address
    local mounted <close> = assert(Directory.mount(cmd, address))
    does(cmd)
    mounted:close()
    files:close()
  end)
end

--- Opens a new id, and returns its `ctl` and its directory.
local function clone(cmd: string): integer, string
  local ctl = open(cmd .. "/clone", sys.O_RDWR)
  local id = assert(sys.read(ctl, 100))
  assert(id:find("^%l[%l%d]+\n$") ~= nil and #id == 9, id)
  return ctl, cmd .. "/" .. id:sub(1, 8)
end

local function say(ctl: integer, text: string): (true) | (nil, string)
  local put, why = sys.write(ctl, text)
  if put == nil then return nil, why end
  return true
end

local function value_of(text: string, name: string): string
  return tostring(assert(Json.decode_object(text))[name])
end

local function test_a_command_reads_writes_and_ends(tmp: string)
  served(tmp, function(cmd: string)
    local ctl, at = clone(cmd)
    assert(table.concat(assert(Fs.list(at)), " ") == "ctl data status stderr wait")
    local readme = assert(Fs.read(cmd .. "/README"))
    for _, name in ipairs({ "clone", "ID/ctl", "ID/data", "ID/status", "ID/stderr", "ID/wait" }) do
      assert(readme:find("\n    " .. name .. " ", 1, true) ~= nil, name)
    end
    assert(value_of(assert(Fs.read(at .. "/status")), "state") == "open")
    local stderr = open(at .. "/stderr", sys.O_RDONLY)
    assert(say(ctl, "dir " .. tmp .. "\nenv WORD=a b\n" .. [[exec ["cosmic", "sh", "-c", "pwd; echo $WORD >&2; cat; exit 3"] ]]))
    local running = assert(Fs.read(at .. "/status"))
    assert(value_of(running, "state") == "running" and value_of(running, "dir") == tmp, running)
    local input = open(at .. "/data", sys.O_WRONLY)
    assert(sys.write(input, "typed\n"))
    close(input)
    local output = open(at .. "/data", sys.O_RDONLY)
    local said = all_of(output)
    assert(said == assert(sys.realpath(tmp)) .. "\ntyped\n", said)
    assert(all_of(stderr) == "a b\n")
    local ended = assert(Fs.read(at .. "/wait"))
    assert(value_of(ended, "code") == "3" and value_of(ended, "signal") == "nil", ended)
    assert(value_of(assert(Fs.read(at .. "/status")), "state") == "done")
    assert(say(ctl, "kill"))
    local again, why = say(ctl, "exec true")
    assert(again == nil and why:find("open clone for another one", 1, true) ~= nil, why)
    close(output)
    close(stderr)
    assert(table.concat(assert(Fs.list(cmd)), " "):find("clone", 1, true) ~= nil)
    drop(ctl)
    assert(table.concat(assert(Fs.list(cmd)), " ") == "README clone")
  end)
end

local function test_what_ctl_refuses(tmp: string)
  served(tmp, function(cmd: string)
    local ctl, at = clone(cmd)
    for _, one in ipairs({
        { "exec", "use: exec WORD..." }, { "exec [1]", "a list of strings" }, { 'exec ["a", null]', "a list of strings" }, { "exec [\"a\"", "" },
        { "exec no-such-program-here", "no-such-program-here" }, { "signal 0", "from 1 to 64" }, { "kill", "exec starts" },
        { "dir", "dir PATH" }, { "env A", "NAME=VALUE" }, { "nice 3", "no such command. Use dir, env, exec, kill or signal" },
    }) do
      local done, why = say(ctl, one[1]!)
      assert(done == nil and why:find(one[2]!, 1, true) ~= nil, one[1]! .. ": " .. tostring(why))
    end
    local got, why = Fs.read(at .. "/data")
    assert(got == nil and tostring(why):find("exec starts the command first", 1, true) ~= nil, tostring(why))
    -- A refused start leaves the id as it was.
    assert(say(ctl, [[exec ["cosmic", "sh", "-c", "echo one  two"] ]]))
    assert(assert(Fs.read(at .. "/data")) == "one two\n")
    drop(ctl)
  end)
end

local function gone(pid: integer): boolean
  local is_gone, why = Proc.gone(pid)
  assert(is_gone ~= nil, tostring(why))
  return is_gone == true
end

--- Whether the process `pid` is gone within a few seconds.
local function goes(pid: integer): boolean
  for _ = 1, 1000 do
    if gone(pid) then return true end
    assert(Clock.sleep(Clock.ms(5)))
  end
  return false
end

local function pid_of(at: string): integer
  return assert(math.tointeger(tonumber(value_of(assert(Fs.read(at .. "/status")), "pid"))))
end

local function test_a_signal_and_the_last_close_end_it(tmp: string)
  served(tmp, function(cmd: string)
    local ctl, at = clone(cmd)
    assert(say(ctl, SLEEP))
    local ended = ""
    local waits = Poll.spawn(function() ended = assert(Fs.read(at .. "/wait")) end)
    assert(Clock.sleep(Clock.ms(20)))
    assert(ended == "")
    assert(say(ctl, "signal 15"))
    assert(waits:join())
    assert(value_of(ended, "signal") == "15", ended)
    close(ctl)

    local other, there = clone(cmd)
    assert(say(other, SLEEP))
    local pid = pid_of(there)
    local data = open(there .. "/data", sys.O_RDONLY)
    close(other)
    assert(not gone(pid), "data is still open")
    close(data)
    assert(goes(pid))
    assert(Fs.status(there) == nil or not assert(Fs.status(there)).exists)
  end)
end

--- More output than fits waits for the reader, and none of it is lost.
local function test_much_output(tmp: string)
  served(tmp, function(cmd: string)
    local ctl, at = clone(cmd)
    assert(say(ctl, "exec " .. [=[["cosmic", "sh", "-c", "head -c 1000000 /dev/zero"]]=]))
    assert(Clock.sleep(Clock.ms(50)))
    assert(#assert(Fs.read(at .. "/data")) == 1000000)
    assert(value_of(assert(Fs.read(at .. "/wait")), "code") == "0")
    close(ctl)
  end)
end

--- A program that is killed takes its commands with it, also one that has a write that waits.
local function test_a_lost_client_ends_its_command(tmp: string)
  served(tmp, function(cmd: string)
    local argv, env, fds = Proc.relaunch_command({ "sh", "-c",
      "{ read id; echo '" .. SLEEP .. "' >&0; cat /cmd/$id/status; head -c 1000000 /dev/zero > /cmd/$id/data; } <> /cmd/clone" }, nil, nil, false)
    assert(argv ~= nil, tostring(env))
    local words: mut {string} = {}
    for i, word in ipairs(argv) do
      words[i] = word:gsub("/cmd/", cmd .. "/")
    end
    local child <close> = assert(Child.start(words, {
      env = env, fds = fds, stdin = "null", stdout = "stream", timeout_ns = Clock.seconds(60),
    }))
    local status, why = Stream.lines(assert(child.stdout_stream), 1 << 16):next()
    assert(status ~= nil and status ~= false, tostring(why))
    local pid = assert(math.tointeger(tonumber(value_of(status, "pid"))))
    assert(Clock.sleep(Clock.ms(50)))
    assert(not gone(pid))
    assert(child:stop(sys.SIGKILL))
    assert(goes(pid))
  end)
end

local function test_the_word_cosmic_is_this_program(tmp: string)
  served(tmp, function(cmd: string)
    local ctl, at = clone(cmd)
    local done, why = say(ctl, [[exec ["cosmic", "sh", "-c", "echo $((40 + 2))"] ]])
    assert(done ~= nil, tostring(why))
    assert(assert(Fs.read(at .. "/data")) == "42\n")
    close(ctl)
  end)
end

--- Another word is looked up in the PATH of the command: what is there and is no program is refused as such.
local function test_a_name_in_the_path(tmp: string)
  assert(Fs.write(tmp .. "/named", "no program"))
  served(tmp, function(cmd: string)
    local ctl, _ = clone(cmd)
    local before, missing = say(ctl, "exec named")
    local after, found = say(ctl, "env PATH=" .. tmp .. "\nexec named")
    drop(ctl)
    assert(before == nil and missing:find("No such file", 1, true) ~= nil, missing)
    assert(after == nil and found:find("Permission denied", 1, true) ~= nil, found)
  end)
end

--- A read that was cut off and is asked again for fewer bytes loses none.
local function test_a_read_again_loses_nothing(tmp: string)
  served(tmp, function(cmd: string)
    local ctl, at = clone(cmd)
    assert(say(ctl, 'exec ["cosmic", "sh", "-c", "printf 0123456789"]'))
    local data = open(at .. "/data", sys.O_RDONLY)
    assert(sys.pread(data, 10, 0) == "0123456789")
    assert(sys.pread(data, 4, 0) == "0123")
    assert(sys.pread(data, 10, 4) == "456789")
    close(data)
    close(ctl)
  end)
end

local function test_its_entries_are_as_in_each_service(tmp: string)
  served(tmp, function(cmd: string)
    Entries.check(cmd, {})
  end)
end
