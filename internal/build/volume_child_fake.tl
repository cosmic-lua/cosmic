--- Child program for cosmic/volume_child_test.tl, built as a main with [`Fake.build`]. By default, it reports where
--- it is, copies its input to its output and to the file named by its first argument, and writes to standard error.
--- With "starts", a program, and a directory, it starts that program in that directory with the remaining arguments,
--- prints that it started, and waits for it. Its exit status is the program's, or 100 if starting left a descriptor
--- open. With "become", a program, and an argument, it becomes that program with that argument. Leading arguments
--- "without" and a file remove that file first.

local Child = require("cosmic.child")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
-- A program must load this module to receive its parent's volumes.
local _ = require("cosmic.volume")

--- Returns the first unused descriptor numbers.
local function free(): string
  local fds: mut {integer} = {}
  for i = 1, 16 do
    local fd = assert(sys.dup(1))
    fds[i] = fd
  end
  for _, fd in ipairs(fds) do
    assert(sys.close(fd))
  end
  return table.concat(fds, " ")
end

local function main(given: {string}): integer
  local words = given
  if words[1] == "without" then
    assert(Fs.remove(words[2]!))
    words = table.move(words, 3, #words, 1, {})
  end
  if words[1] == "starts" then
    local env = Env.all()
    -- A start by another name, which this one is not to take for its own.
    env["COSMIC_PORTABLE_CORE_HASHED"] = "1"
    env["COSMIC_PORTABLE_ARTIFACT_FD"] = "254"
    env["COSMIC_PORTABLE_CORE_FD"] = "255"
    -- The connection to who serves the files stays open.
    assert(Fs.stat(words[2]!))
    local before = free()
    local started = assert(Child.start({ words[2]!, table.unpack(words, 4) }, { env = env, cwd = words[3]!, timeout_ns = Child.FOREVER }))
    assert(Fs.stdout:write("started\n"))
    local code = assert(started:wait()).code or 101
    assert(started:close())
    return if free() == before then code else 100 end
  end
  if words[1] == "become" then
    error(tostring(Proc.exec({ assert(words[2]), assert(words[3]) })))
  end
  local input = assert(Stream.read_all(Stream.from_fd(0)))
  print("in " .. assert(sys.getcwd()))
  print(input)
  assert(Fs.stderr:write("and an error\n"))
  local name = words[1]
  if name ~= nil then assert(Fs.write(name, input)) end
  return 0
end

return main
