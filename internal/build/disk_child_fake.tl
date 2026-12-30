--- The child of internal/cosmic/disk_server_test.tl, a main for [`Fake.build`]. It uses a disk that its parent serves:
---
--- - "files DIR" makes, writes at an offset, renames and removes files in DIR, then prints what is there;
--- - "sql DB COUNT" adds COUNT rows to the database DB, one transaction each, then prints how many rows it holds;
--- - "hold FILE" holds an exclusive flock on FILE, prints "held", and waits until it is killed;
--- - "watch FILE COUNT" prints "watching", then a line for each of COUNT changes of FILE;
--- - "write FILE TEXT" writes TEXT to FILE;
--- - "try FILE" prints "held" if it gets an exclusive flock on FILE at once, or the errno name if not.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Watch = require("cosmic.watch")
-- A program must load this module to have its parent's disks.
local _ = require("cosmic.volume")

local function files(dir: string)
  assert(Fs.mkdirs(dir .. "/d"))
  assert(Fs.write(dir .. "/d/a", "hello world"))
  local fd = assert(sys.open(dir .. "/d/a", sys.O_RDWR))
  assert(sys.lseek(fd, 6, sys.SEEK_SET))
  assert(assert(sys.write(fd, "WORLD")) == 5)
  assert(sys.close(fd))
  assert(Fs.rename(dir .. "/d/a", dir .. "/d/b"))
  assert(Fs.write(dir .. "/d/c", "gone soon"))
  assert(Fs.remove(dir .. "/d/c"))
  assert(Fs.chmod(dir .. "/d/b", 0x180))
  local names: mut {string} = {}
  for _, name in ipairs(assert(Fs.list(dir .. "/d"))) do
    names[#names + 1] = name
  end
  table.sort(names)
  print(table.concat(names, " ") .. ": " .. assert(Fs.read(dir .. "/d/b")))
end

local function sql(path: string, count: integer)
  local db <close> = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("CREATE TABLE IF NOT EXISTS t (n INTEGER)"))
  for i = 1, count do
    assert(db:exec("BEGIN IMMEDIATE"))
    assert(db:exec("INSERT INTO t VALUES (" .. tostring(i) .. ")"))
    assert(db:exec("COMMIT"))
  end
  print(tostring(assert(db:one("SELECT count(*) AS n FROM t")):integer(1)))
end

local function main(words: {string}): integer
  local verb, path, data = words[1] or "", words[2] or "", words[3] or ""
  if verb == "files" then
    files(path)
  elseif verb == "sql" then
    sql(path, math.tointeger(tonumber(data)) or 0)
  elseif verb == "write" then
    assert(Fs.write(path, data))
  elseif verb == "watch" then
    Poll.run(function()
      local watch <close> = assert(Watch.open({ path }))
      assert(Fs.stdout:write("watching\n"))
      for _ = 1, math.tointeger(tonumber(data)) or 0 do
        local changed = assert(watch:wait(Clock.seconds(20)))
        assert(Fs.stdout:write("changed " .. table.concat(changed, " ") .. "\n"))
      end
    end)
  elseif verb == "hold" or verb == "try" then
    local fd = assert(sys.open(path, sys.O_RDWR | sys.O_CREAT, 0x1a4))
    local held, _, errno = sys.flock(fd, "exclusive", if verb == "try" then 0 else nil end)
    -- Written at once, as the parent waits for it while this one waits to be killed.
    assert(Fs.stdout:write((if held then "held" else sys.errno_name(errno) or tostring(errno) end) .. "\n"))
    if verb == "hold" then
      while true do
        local _, _ = Clock.sleep(Clock.seconds(1))
      end
    end
  end
  return 0
end

return main
