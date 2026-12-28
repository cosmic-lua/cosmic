--- The fake for core/syscalls_tool_test.tl, a [`cosmic.fake`] main that a confined child runs. Its first argument
--- names the case, and the rest are that case's arguments.

local Fs = require("cosmic.fs")
local Steps = require("cosmic.fake.steps")
local steps_fixture = require("internal.build.steps_fixture")
local sys = require("cosmic.sys")

local int = Steps.int

--- Prints `yes` if `step` succeeds and `no` if it fails, without printing the failure.
local function either(step: function(): integer?, yes: string, no: string): integer?
  return Steps.print(if Steps.attempt(step) then yes else no end)
end

--- Prints `text` if `step` fails, without printing the failure (like `step || print text` in a shell).
local function unless(step: function(): integer?, text: string): integer?
  if Steps.attempt(step) then return nil end
  return Steps.print(text)
end

--- Cases by name. Each receives the arguments after its name.
local cases: {string:function({string}): integer} = {
  print = function(words: {string}): integer
    return Steps.print(table.concat(words, " ")) or 0
  end,
  -- Exits with status `words[1]`, or 2 if `words[1]` is missing or not an integer.
  exit = function(words: {string}): integer return math.tointeger(tonumber(words[1] or "")) or 2 end,
  cat = function(words: {string}): integer return Steps.cat(words[1]!) or 0 end,
  sleep = function(words: {string}): integer return Steps.sleep(int(words[1]!)) or 0 end,
  -- Runs from directory `tmp`, with `words[1]` as the real path of link's target. Reports which of the given paths it
  -- can read and write.
  unveiled = function(words: {string}): integer
    local real = words[1]!
    return Steps.cat("link/f") or Steps.print("") or
      either(function(): integer? return Steps.present("out/f") end, "outside-seen", "outside-absent") or
      Steps.cat(real .. "/f") or Steps.print("") or
      unless(function(): integer? return Steps.write("link/g", "x") end, "read-only") or
      Steps.write("w/f", "w") or Steps.cat("w/f") or steps_fixture.status_field("CapEff") or
      unless(function(): integer?
        return Steps.present("/proc/self/net/dev") or Steps.grep_count("/proc/self/net/dev", ":")
      end, "1") or 0
  end,
  -- Reports the state of /dev/fd, directory `words[1]` (created above a given path), its /tmp, and /proc.
  mirrored = function(words: {string}): integer
    return Steps.present("/dev/fd/0") or Steps.print("fd") or Steps.mode(words[1]!) or
      Steps.list("/tmp") or Steps.write("/tmp/f", "t") or Steps.cat("/tmp/f") or
      either(function(): integer? return Steps.present("/proc/sys") end, "host-proc", "own-proc") or
      either(function(): integer? return Steps.writable("/proc/self/uid_map") end, "own-writable", "own-read-only") or
      unless(function(): integer? return Steps.writable("/proc/sys/vm/swappiness") end, "sys-read-only") or 0
  end,
  -- Prints its IDs, capabilities, user map, and mounts, with each section labeled. Then prints the Uid that program
  -- `words[1]` (a setuid copy of this fake) runs as.
  ids = function(words: {string}): integer
    return steps_fixture.status_field("Uid") or steps_fixture.status_field("Gid") or steps_fixture.status_field("Groups") or
      steps_fixture.status_field("CapEff") or Steps.print("uid_map") or Steps.cat("/proc/self/uid_map") or
      Steps.print("mountinfo") or Steps.cat("/proc/self/mountinfo") or Steps.print("setuid") or
      Steps.run({ words[1]!, "status-field", "Uid" }) or 0
  end,
  ["status-field"] = function(words: {string}): integer
    return steps_fixture.status_field(words[1]!) or 0
  end,
  -- Prints `first` if `words[1]` exists, then `last` if `words[2]` exists.
  ["first-and-last"] = function(words: {string}): integer
    return Steps.present(words[1]!) or Steps.print("first") or Steps.present(words[2]!) or
      Steps.print("last") or 0
  end,
  -- Runs in /tree, with `words[1]` as the tree's path on the host. Reports what it can read and write at its given
  -- paths.
  placed = function(words: {string}): integer
    return Steps.cat("sub/f") or Steps.print("") or Steps.cwd() or
      either(function(): integer? return Steps.present(words[1]!) end, "own-name", "no-own-name") or
      Steps.write("/tmp/g", "w") or Steps.print("tmp-written") or
      unless(function(): integer? return Steps.write("sub/g", "x") end, "tree-read-only") or 0
  end,
  -- Prints one line for each path in `words` without following symlinks: its kind and, for a link, its target (or
  -- "none" if missing). Then prints the contents of the last path, following all links.
  kinds = function(words: {string}): integer
    for _, word in ipairs(words) do
      local st, _ = sys.lstat(word)
      local said = if st == nil then "none" else st.kind end
      if st ~= nil and st.kind == "link" then
        local led, why = sys.readlink(word)
        said = said .. " " .. (led or why)
      end
      local failed = Steps.print(said)
      if failed ~= nil then return failed end
    end
    return Steps.cat(words[#words]!) or 0
  end,
  -- Prints its PID as reported by its /proc, and that /proc's mounts.
  ["pid-and-mounts"] = function(_: {string}): integer
    return steps_fixture.status_field("Pid") or Steps.cat("/proc/self/mountinfo") or 0
  end,
  -- Prints its PID, whether it could kill and see external PID `words[1]`, its init's name, and the entries in its
  -- /proc.
  outside = function(words: {string}): integer
    local pid = words[1]!
    return steps_fixture.status_field("Pid") or
      either(function(): integer? return Steps.signal("KILL", int(pid)) end, "killed", "spared") or
      either(function(): integer? return Steps.present("/proc/" .. pid) end, "seen", "unseen") or
      Steps.cat("/proc/1/comm") or Steps.list("/proc") or 0
  end,
  -- Sends itself SIGTERM and exits with 3 if the signal does not terminate it.
  ["signal-then-exit"] = function(_: {string}): integer return Steps.signal("TERM") or 3 end,
  -- Starts the program with the following arguments and leaves it running.
  start = function(argv: {string}): integer return Steps.finish(Steps.start(argv) or 0) end,
  -- Starts the program with the following arguments, then prints `started`.
  ["start-then-print"] = function(argv: {string}): integer
    return Steps.finish(Steps.start(argv) or Steps.print("started") or 0)
  end,
  -- Runs `words[1]` (this fake) to start a sleeping copy that outlives its parent as an orphan. Then sleeps and
  -- prints its init's name and the entries in its /proc.
  orphan = function(words: {string}): integer
    local program = words[1]!
    return Steps.run({ program, "start", program, "sleep", "100" }) or Steps.sleep(1000) or
      Steps.cat("/proc/1/comm") or Steps.list("/proc") or 0
  end,
  -- Prints the contents of `words[1]`, then `fd <n> <target>` for each open file descriptor reported by its /proc.
  bound = function(words: {string}): integer
    local failed = Steps.cat(words[1]!)
    if failed ~= nil then return failed end
    local names, trouble = Fs.list("/proc/self/fd")
    if names == nil then return Steps.fail("/proc/self/fd", tostring(trouble)) end
    for _, name in ipairs(names) do
      local target, _ = sys.readlink("/proc/self/fd/" .. name)
      failed = Steps.print("fd " .. name .. " " .. (target or "?"))
      if failed ~= nil then return failed end
    end
    return 0
  end,
  swap = function(words: {string}): integer
    return Steps.swap(words[1]!, words[2]!, words[3]!, words[4]!)
  end,
  -- Repeatedly moves directory `words[1]` to `words[2]` and back until file `words[3]` exists, simulating a program
  -- writing beneath a grant while a sandbox starts.
  rename = function(words: {string}): integer
    local dir, aside, stop = words[1]!, words[2]!, words[3]!
    while true do
      local stopped, _, _ = sys.access(stop, 0)
      if stopped then break end
      assert(sys.rename(dir, aside))
      assert(sys.rename(aside, dir))
    end
    return 0
  end,
  -- Its audit login id, a try at setting it to its own uid (`set` or `refused`),
  -- and the id again.
  loginuid = function(_: {string}): integer
    local step = Steps.cat("/proc/self/loginuid")
    if step ~= nil then return step end
    local fd, _ = sys.open("/proc/self/loginuid", sys.O_WRONLY)
    local written: integer? = nil
    if fd ~= nil then
      local count, _ = sys.write(fd, tostring(sys.geteuid()))
      written = count
      local _, _ = sys.close(fd)
    end
    return Steps.print(if written ~= nil then "\nset" else "\nrefused" end) or
      Steps.cat("/proc/self/loginuid") or 0
  end,
  -- Each file of /proc that opens to write, then `done`.
  ["find-writable"] = function(_: {string}): integer
    return Steps.find_writable("/proc") or Steps.print("done") or 0
  end,
  -- Reports whether /proc/sys/vm/swappiness and /proc/sys/kernel/hostname can be opened for writing.
  ["proc-writes"] = function(_: {string}): integer
    return either(function(): integer? return Steps.writable("/proc/sys/vm/swappiness") end,
      "sys-writable", "sys-read-only") or
      either(function(): integer? return Steps.writable("/proc/sys/kernel/hostname") end,
        "name-writable", "name-read-only") or 0
  end,
}

local function main(argv: {string}): integer
  return Steps.dispatch("syscalls tool fake", cases, argv)
end

return main
