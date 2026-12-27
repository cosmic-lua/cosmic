--- How the interop setups of tailnet-interop.yml (tailnet.tl, wireguard.tl) run the host's programs, and reach the
--- job's later steps.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")

local record Host
end

--- The longest one command may take: an image is pulled, or a package installed.
local COMMAND_NS <const> = Clock.minutes(10)

--- `argv`, its program found on PATH.
local function found(argv: {string}): {string}
  local program, _ = Proc.find(argv[1]!)
  return { program or argv[1]!, table.unpack(argv, 2) }
end

--- What `argv` writes to standard output, given `input` on its standard input. Raises where it cannot run or fails;
--- what it says on standard error is this program's.
function Host.run(argv: {string}, input?: string): string
  local ran = Child.run(found(argv), { input = input, stdin = if input == nil then "null" else nil end, stdout = "capture",
    timeout_ns = COMMAND_NS })!
  -- No argument is told: some are keys.
  assert(ran.ok, argv[1]! .. " " .. (argv[2] or "") .. " exited " .. tostring(Child.shell_status(ran)))
  return ran.stdout or ""
end

--- Runs `argv`, and shows what it says: whether it succeeded.
function Host.try(argv: {string}): boolean
  local ran, why = Child.run(found(argv), { stdin = "null", timeout_ns = COMMAND_NS })
  if ran == nil then print(tostring(why)) end
  return ran ~= nil and ran.ok
end

--- What `argv` writes to standard output, or nil and what it says on standard error where it fails.
function Host.ask(argv: {string}): string?, string
  local ran, why = Child.run(found(argv), { stdin = "null", stdout = "capture", stderr = "capture", timeout_ns = COMMAND_NS })
  if ran == nil then return nil, tostring(why) end
  if not ran.ok then return nil, ran.stderr or "" end
  return ran.stdout or "", ""
end

--- Calls `missing` until it returns nil, at most 60 times a second apart. Then it raises, with why the last call said
--- that `what` is not there.
function Host.await(what: string, missing: function(): string?)
  local why: string? = nil
  for _ = 1, 60 do
    why = missing()
    if why == nil then return end
    local _, _ = Clock.sleep(Clock.seconds(1))
  end
  error("gave up waiting for " .. what .. ": " .. tostring(why), 0)
end

--- Keeps `text` out of the job's log.
function Host.mask(text: string)
  if Env.get("GITHUB_ENV") ~= nil then print("::add-mask::" .. text) end
end

--- Gives the job's later steps the variable `name`; prints it for a run by hand.
function Host.export(name: string, value: string)
  local path = Env.get("GITHUB_ENV")
  if path == nil then
    print(name .. "=" .. value)
  else
    Fs.append(path, name .. "=" .. value .. "\n")!
  end
end

--- The program `file`, whose word names one of `commands`.
function Host.main(argv: {string}, file: string, commands: {string: function()}): integer
  local command = commands[argv[1] or ""]
  if command == nil or argv[2] ~= nil then
    local _, _ = Fs.stderr:write("usage: bin/cosmic " .. file .. " start|logs|stop\n")
    return 2
  end
  command()
  return 0
end

--- `argv`, as root.
function Host.as_root(argv: {string}): {string}
  if sys.getuid() == 0 then return argv end
  return { "sudo", table.unpack(argv) }
end

return Host
