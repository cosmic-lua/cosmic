--- Run by core/wasm/host_check.mjs, which holds it to what it prints.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local Tls = require("cosmic.tls")
local Worker = require("cosmic.agent.worker")
local sys = require("cosmic.sys")

--- Runs this program again as a child, with the word `word`.
local function child(word: string, options: Child.Options): Child.Result
  local argv, env, fds, cwd = Proc.relaunch_command({ word })
  if argv == nil then error(tostring(env)) end
  return assert(Child.run(argv, { ...options, env = env, fds = fds, cwd = cwd }))
end

--- What a child does: `count` reads its input, `sleep` waits longer than it is let, `lock` asks for a held lock, and
--- `long` prints more than a pipe is said to have room for.
local function in_child(word: string): integer
  if word == "sleep" then
    assert(Clock.sleep(Clock.seconds(100)))
  elseif word == "long" then
    for _ = 1, 6 do
      print(string.rep("y", 49999))
    end
  elseif word == "lock" then
    local file = assert(sys.open("/tmp/held", sys.O_RDWR, 0))
    local held, _ = sys.flock(file, "exclusive", 0)
    print("child's lock " .. tostring(held == true))
  else
    local count = 0
    while true do
      local got, trouble, errno = sys.read(0, 65536)
      if got == "" then break end
      if got ~= nil then
        count = count + #got
      elseif errno == sys.EAGAIN then
        assert(Poll.readable(0))
      else
        error(trouble)
      end
    end
    print("child read " .. tostring(count) .. " in " .. assert(sys.getcwd()))
    assert(Fs.write("/tmp/made", "by a child"))
    return 3
  end
  return 0
end

--- Children, links, modes and locks, on files that no other run has.
local function family(): integer
  local counted = child("count", { input = string.rep("x", 300000), stdout = "capture", timeout_ns = Clock.seconds(20) })
  print("exit " .. tostring(counted.code) .. ", " .. tostring(counted.stdout) .. assert(Fs.read("/tmp/made")))
  -- The page's own input, which comes while the child waits for it.
  local handed = child("count", { stdin = "inherit", timeout_ns = Clock.seconds(20) })
  local long = child("long", { stdout = "capture", timeout_ns = Clock.seconds(20) })
  print("exit " .. tostring(handed.code) .. ", a long output " .. tostring(#(long.stdout or "")) .. " " .. tostring(long.code))
  local slept = child("sleep", { timeout_ns = Clock.ms(100) })
  print("stopped " .. tostring(slept.timed_out))
  local file = assert(sys.open("/tmp/held", sys.O_RDWR | sys.O_CREAT, 0x180))
  assert(sys.flock(file, "exclusive", 0))
  assert(sys.chmod("/tmp/held", 0x1e8))
  local _ = child("lock", { timeout_ns = Clock.seconds(20) })
  assert(sys.close(file))
  local _ = child("lock", { timeout_ns = Clock.seconds(20) })
  assert(sys.symlink("held", "/tmp/link"))
  assert(sys.chmod("/tmp/link", 0x1e8))
  local gone, _ = sys.unlink("/tmp/link/")
  local null = assert(sys.open("/dev/null", sys.O_RDWR, 0))
  print("unlinked " .. tostring(gone == true) .. ", a terminal " .. tostring(sys.isatty(null)))
  assert(sys.close(null))
  print("mode " .. string.format("%o", assert(sys.stat("/tmp/held")).mode) .. " through " .. assert(sys.readlink("/tmp/link")))
  return 0
end

local function main(words: {string}): integer
  local word = words[1]
  if word == "family" then return family() end
  if word ~= nil then return in_child(word) end
  -- More turns of each loop than the interpreter takes before it renews its own on wasm.
  local turns = 0
  for i = 1, 3000000 do
    turns = turns + (if i % 3 == 0 then 1 else 0 end)
  end
  local n = 0
  while n < 200000 do n = n + 1 end
  repeat n = n + 1 until n == 400000
  for _ in string.gmatch(string.rep("a", 200000), "a") do
    n = n + 1
  end
  print("turns " .. tostring(turns) .. " " .. tostring(n))
  Poll.run(function()
    for i = 1, 2 do
      Poll.spawn(function()
        assert(Clock.sleep(Clock.ms(60 - 25 * i)))
        print("task " .. tostring(i))
      end)
    end
  end)
  local stream = assert(sys.open("/dev/url/echo:", sys.O_RDWR | sys.O_NONBLOCK, 0))
  assert(sys.write(stream, "hello"))
  assert(Poll.readable(stream, Clock.seconds(5)))
  print("echo " .. assert(sys.read(stream, 100)))
  local typed, _ = Fs.stdin:read(100)
  print("typed " .. tostring(typed))
  local conn <close> = assert(Net.connect(Net.tcp("192.0.2.1", 7)))
  assert(conn:write("by address"))
  local back, _ = conn:read(100)
  print("tcp " .. tostring(back))
  print("https " .. assert(Http.request("POST", "https://far.example/x", { body = "sent", classical = true, timeout_ns = Clock.seconds(5) })).body)
  local _, refused = Net.dial("nowhere.example", 7)
  print("refused " .. tostring(refused) .. " " .. tostring(refused!.errno == sys.ECONNREFUSED))
  local _, late = Net.dial("silent.example", 7, { timeout_ns = Clock.ms(20) })
  print("silent " .. late!.kind)
  local _, private = Net.dial("far.example", 7, { public_only = true })
  print("public_only " .. tostring(private))
  -- What the browser does not do of TLS is this program's, never left out.
  local client = assert(Tls.client())
  local _, bare = Net.connect(Net.tcp("192.0.2.2", 443), { tls = client, server_name = "far.example", timeout_ns = Clock.seconds(5) })
  print("tls " .. tostring(bare))
  local _, unpinned = Http.get("https://far.example/", { pin = "sha256//" .. ("A"):rep(43) .. "=", timeout_ns = Clock.seconds(5) })
  print("pin " .. tostring(unpinned))
  print("proxy " .. assert(Http.get("http://plain.example/x", { timeout_ns = Clock.seconds(5) })).body)
  local set = Worker.new({ "page", "agent", "worker" })
  for i = 1, 2 do
    local answer = assert(Worker.run(set, "print(" .. tostring(i) .. ")", { cwd = "/", seconds = 5, modules = {} }))
    print("worker " .. tostring(answer["ok"]) .. " " .. tostring(answer["output"]))
  end
  Worker.close(set)
  print("ended " .. assert(sys.read(assert(sys.open("/dev/url/ended:", sys.O_RDWR | sys.O_NONBLOCK, 0)), 100)))
  local _, held = Worker.run(set, "print(1)", { cwd = "/", policy = { grants = {} } })
  print("held " .. tostring(held))
  local db <close> = assert(Sqlite.open("/data/visits.db", { writable = true }))
  assert(db:exec("CREATE TABLE IF NOT EXISTS visits (id INTEGER PRIMARY KEY); INSERT INTO visits DEFAULT VALUES"))
  print("visits " .. tostring(assert(db:one("SELECT count(*) FROM visits")):as_text(1)))
  return 7
end

return main
