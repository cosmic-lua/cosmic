--- The fake of the tests of Seatbelt's hold on a child
--- (cosmic/child_seatbelt_test.tl, cosmic/child_seatbelt_terminal_test.tl and
--- cosmic/seatbelt_network_probe_test.tl), run as a [`cosmic.fake`] main, so
--- that they need no compiler, perl or nc of the macOS they run on. Its first
--- argument names the case and the rest are that case's words.

local Clock = require("cosmic.clock")
local Dns = require("cosmic.dns")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Steps = require("cosmic.fake.steps")
local process = require("internal.cosmic.process")
local sys = require("cosmic.sys")
local testing = require("internal.cosmic.testing")

--- Says `<name>=ok`, or `<name>=fail errno=<n> (<why>)`, to stdout.
local function say(name: string, done: boolean, why: string?, errno: integer?)
  local _ = Steps.print(name .. (if done then "=ok"
    else "=fail errno=" .. tostring(errno) .. " (" .. tostring(why) .. ")" end))
end

--- Reports what this process can do with the terminal its stdin is on, one
--- `name=value` to a line: its name, whether that name opens again and its
--- mode can be changed, whether /dev/tty opens (and the errno where it does
--- not), whether each of the two lets an ioctl of the terminal through, and
--- whether /dev/tty, which is the session's controlling terminal, is this one: a
--- size set on it is then the size stdin has.
local function terminal(_: {string}): integer
  local name, _ = sys.ttyname(0)
  local _ = Steps.print("ttyname=" .. (name or "none"))
  if name ~= nil then
    local again, why, errno = sys.open(name, sys.O_RDWR | sys.O_NOCTTY)
    say("slave", again ~= nil, why, errno)
    if again ~= nil then
      local changed, changed_why, changed_errno = sys.fchmod(again, 438) -- 0666
      say("chmod", changed, changed_why, changed_errno)
      local _, _ = sys.close(again)
    end
  end
  local sized, sized_why, sized_errno = sys.setwinsize(0, 30, 90)
  say("ioctl", sized, sized_why, sized_errno)
  local tty, why, errno = sys.open("/dev/tty", sys.O_RDWR | sys.O_NOCTTY)
  say("devtty", tty ~= nil, why, errno)
  if tty ~= nil then
    local set, set_why, set_errno = sys.setwinsize(tty, 31, 97)
    say("ttyioctl", set, set_why, set_errno)
    local _, _ = sys.close(tty)
    local size, _ = sys.winsize(0)
    local _ = Steps.print("controlling=" ..
        (if size ~= nil and size.rows == 31 and size.columns == 97 then "stdin" else "other" end))
  end
  return 0
end

--- Asks the name server `words[1]`:`words[2]` for the address of `words[3]`
--- through [`Net.lookup`], whose query is one datagram on a socket it binds nowhere, as a
--- program's own lookup is, and does not wait long for an answer: the test
--- reads the query at the port. Says `asked`.
local function query(words: {string}): integer
  local port = assert(math.tointeger(tonumber(words[2]!)))
  local _, why = Net.lookup(words[3]!, Dns.A,
    { servers = { { host = words[1]!, port = port } }, timeout_ns = Clock.ms(100) })
  return Steps.print("asked: " .. tostring(why)) or 0
end

--- Sends one datagram to `words[1]`:`words[2]` from a socket it binds, says
--- `sent` or why the system refused it, which a lookup's failure does not say.
local function datagram(words: {string}): integer
  local socket, trouble = Net.datagram(Net.udp("0.0.0.0", 0))
  if socket == nil then return Steps.print("bind: " .. tostring(trouble)) or 1 end
  local sent, why = socket:send("ping", Net.udp(words[1]!, assert(math.tointeger(tonumber(words[2]!)))))
  local _, _ = socket:close()
  return Steps.print(if sent then "sent" else "send: " .. tostring(why) end) or 0
end

--- Listens at `words[1]`:`words[2]`, says `listening` once it does or why it
--- cannot, then takes one connection and says what it read of it.
local function listen(words: {string}): integer
  local port = assert(math.tointeger(tonumber(words[2]!)))
  local listener, trouble = Net.listen(Net.tcp(words[1]!, port), { timeout_ns = Clock.seconds(2) })
  if listener == nil then return Steps.print("listen: " .. tostring(trouble)) or 1 end
  local _ = Steps.print("listening")
  local conn, why = listener:accept()
  if conn == nil then return Steps.print("accept: " .. tostring(why)) or 1 end
  local data, _ = conn:read(4096)
  local _, _ = conn:close()
  return Steps.print("read " .. tostring(data)) or 0
end

--- Asks each name server /etc/resolv.conf names for example.com's address by
--- [`Net.lookup`], which is given the server and so reads no configuration itself, and
--- says `answer from <server>` for the first that answers.
local function resolve(_: {string}): integer
  local text, trouble = Fs.read("/etc/resolv.conf")
  if text == nil then return Steps.print("read resolv.conf: " .. tostring(trouble)) or 1 end
  for line in text:gmatch("[^\n]+") do
    local server = line:match("^nameserver%s+(%d+%.%d+%.%d+%.%d+)")
    if server ~= nil then
      local found, why = Net.lookup("example.com", Dns.A,
        { servers = { { host = server, port = 53 } }, timeout_ns = Clock.seconds(2) })
      if found ~= nil and #found > 0 then return Steps.print("answer from " .. server) or 0 end
      local _ = Steps.print("no answer from " .. server .. ": " .. tostring(why))
    end
  end
  return 1
end

--- Each case, handed the words past its name.
local cases: {string:function({string}): integer} = {
  terminal = terminal,
  -- Connects to `words[1]`:`words[2]` over TCP.
  connect = function(words: {string}): integer
    return Steps.connect_tcp(words[1]!, assert(math.tointeger(tonumber(words[2]!)))) or 0
  end,
  -- Connects to the unix socket `words[1]`.
  ["connect-unix"] = function(words: {string}): integer return Steps.connect(words[1]!) or 0 end,
  query = query,
  datagram = datagram,
  listen = listen,
  resolve = resolve,
  -- Says for each kind of System V object `<kind>=made <id>`, which the test
  -- removes, or why it could not make one.
  sysv = function(_: {string}): integer
    for _, kind in ipairs({ "shm", "sem", "msg" }) do
      local id, why, errno = testing.sysv_make(kind)
      if id ~= nil then
        local _ = Steps.print(kind .. "=made " .. tostring(id))
      else
        say(kind, false, why, errno)
      end
    end
    return 0
  end,
  -- Starts this program, `words[1]`, again as the case "stay" and ends once
  -- that copy has left this process's session and written its pid file
  -- `words[2]`: until then the end of the run would end the copy too.
  leave = function(words: {string}): integer
    local program, pidfile = words[1]!, words[2]!
    local pid, why = process.spawn({ path = program, argv = { program, "stay", pidfile } })
    if pid == nil then return Steps.fail("spawn", why) end
    return Steps.wait_for(pidfile) or 0
  end,
  -- Leads a session of its own, then writes its pid file whole by a rename. It
  -- ends by itself in time, since a test that fails may leave it.
  stay = function(words: {string}): integer
    local session, why = sys.setsid()
    if session == nil then return Steps.fail("setsid", why) end
    return Steps.write_pid(words[1]! .. ".new") or Steps.rename(words[1]! .. ".new", words[1]!) or
      Steps.sleep(120000) or 0
  end,
}

local function main(argv: {string}): integer
  return Steps.dispatch("seatbelt_fake", cases, argv)
end

return main
