--- The child of cosmic/directory_test.tl, a main for [`Fake.build`]: "read", "write", "append", "cancelled" (a task that is
--- cancelled as it holds the file open), "killed" (so too, by a kill), "beside" (reads of a task, and of a coroutine
--- that may not wait, by turns), "both" (an append to a file that is read too), "many" (as many reads at once),
--- "ask" (a question and its answer) or "follow", and the file; "serve", which has files of its own at the second path until
--- its input ends, with one that reads the file "echo" of the first; or "upper" or "lower", which copies its input in such letters.

local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
-- What a program must hold to have its parent's directories.
local _ = require("cosmic.volume")

local function main(words: {string}): integer
  local verb, path, data = words[1] or "", words[2] or "", words[3] or ""
  if verb == "read" then
    local text, why = Fs.read(path)
    print(text or tostring(why))
  elseif verb == "write" then
    local ok, why = Fs.write(path, data)
    if ok == nil then print(tostring(why)) end
  elseif verb == "append" then
    local ok, why = Fs.append(path, data)
    if ok == nil then print(tostring(why)) end
  elseif verb == "cancelled" or verb == "killed" then
    Poll.run(function()
      local wrote = false
      local task = Poll.spawn(function()
        local file <close> = assert(Fs.open_write(path))
        assert(file:write(data))
        wrote = true
        local _, _ = Clock.sleep(Clock.seconds(30))
      end)
      while not wrote do
        assert(Clock.sleep(Clock.ms(1)))
      end
      if verb == "killed" then task:kill() else task:cancel() end
    end)
  elseif verb == "beside" then
    local rounds = math.tointeger(tonumber(data)) or 0
    Poll.run(function()
      local task = Poll.spawn(function()
        for _ = 1, rounds do
          assert(Fs.read(path))
        end
      end)
      for _ = 1, rounds do
        local text, why: string?, Failure? = nil, nil
        repeat
          assert(Clock.sleep(0))
          coroutine.wrap(function() text, why = Fs.read(path) end)()
          -- Beside a task that sends, the read is refused at once.
        until text ~= nil or tostring(why):find("while a task sends", 1, true) == nil
        assert(text ~= nil, tostring(why))
      end
      assert(task:join())
    end)
    print(assert(Fs.read(path)))
  elseif verb == "both" then
    local fd = assert(sys.open(path, sys.O_RDWR | sys.O_APPEND))
    assert(assert(sys.write(fd, data)) == #data)
    print(assert(sys.pread(fd, 100, 0)))
    assert(sys.close(fd))
  elseif verb == "ask" then
    local fd = assert(sys.open(path, sys.O_RDWR))
    assert(assert(sys.write(fd, data)) == #data)
    print(assert(sys.pread(fd, 100, 0)))
    assert(sys.close(fd))
  elseif verb == "serve" then
    Poll.run(function()
      local directory <close> = assert(Directory.serve(data, function(name: string): Directory.File?
        if name == "body" then return { read = function(): string return "of the child" end } end
        if name == "echo" then
          return { read = function(): string
            return "child(" .. assert(Fs.read(path .. "/echo")) .. ")"
          end }
        end
        return if name == "" then { names = function(): {string} return {} end } else nil end
      end))
      print(directory.server!.listener.address.path)
      assert(Fs.stdout:sync())
      assert(Poll.readable(0, Clock.seconds(30)))
    end)
  elseif verb == "many" then
    local got = 0
    Poll.run(function()
      for _ = 1, math.tointeger(tonumber(data)) or 0 do
        local _ = Poll.spawn(function()
          assert(Fs.read(path))
          got = got + 1
        end)
      end
    end)
    print(got)
  elseif verb == "lower" then
    assert(Fs.stdout:write(assert(Stream.read_all(Stream.from_fd(0))):lower()))
  elseif verb == "upper" then
    assert(Fs.stdout:write(assert(Stream.read_all(Stream.from_fd(0))):upper()))
  else
    local file <close> = assert(Fs.open_read(path))
    local lines = Stream.lines(Stream.from_fd(file.fd))
    while true do
      local line, why = lines:next()
      if line == false then break end
      if line == nil then
        print(why.message)
        break
      end
      print(line)
      if line == data then break end
    end
  end
  return 0
end

return main
