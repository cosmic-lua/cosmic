--- What the live processes of this host hold, asked of the system once for each pass that removes from a cache
--- ([`internal.build.cache_lifetime`], [`internal.build.cache_places`], [`internal.build.launcher_cores`]):
--- [`internal.cosmic.holders`] by `/proc`, and lsof(8) on macOS, which has none.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local sys = require("cosmic.sys")
local holders = require("internal.cosmic.holders")

local record host_holders
  --- A question of what live processes hold, asked of the system once, when a pass first has something to remove
  --- ([`host_holders.held`]).
  record Asker
    --- The `/proc` to ask in, where it is not this system's own.
    procs?: string
    --- How long the asking took, in nanoseconds.
    mut took_ns: integer
    mut asked: boolean
    mut holders?: {holders.Holder}
  end
end

--- A name as lsof(8) prints it, back as it is but for its control bytes ([`host_holders.of_lsof`]): another byte it
--- takes for unprintable is `\x` and two hex digits, or a letter after a backslash, and a backslash is two.
local function unescaped(name: string): string
  local letters: {string:string} = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
  local out: mut {string} = {}
  local at = 1
  while at <= #name do
    local plain = name:match("^[^\\]+", at)
    local hex = name:match("^\\x(%x%x)", at)
    if plain ~= nil then
      out[#out + 1] = plain
      at = at + #plain
    elseif hex ~= nil then
      out[#out + 1] = string.char(math.tointeger(tonumber(hex, 16)) or 0)
      at = at + 4
    else
      local letter = name:sub(at + 1, at + 1)
      out[#out + 1] = letters[letter] or letter
      at = at + 2
    end
  end
  return table.concat(out)
end

--- What `text`, printed by `lsof -F pnDi`, says processes but `own` hold: a line for each field, its letter first, the
--- process's `p`, then for each file `f`, `D`, `i` and `n`. Nil where it names no file at all.
function host_holders.of_lsof(text: string, own: integer): {holders.Holder}?
  local out: mut {holders.Holder} = {}
  local seen = false
  local pid = 0
  local dev: integer? = nil
  local ino: integer? = nil
  for line in text:gmatch("[^\n]+") do
    local kind, value = line:sub(1, 1), line:sub(2)
    if kind == "p" then
      pid = math.tointeger(tonumber(value)) or 0
    end
    if kind == "p" or kind == "f" then
      dev, ino = nil, nil
    elseif kind == "D" then
      dev = math.tointeger(tonumber(value))
    elseif kind == "i" then
      ino = math.tointeger(tonumber(value))
    elseif kind == "n" and value:sub(1, 1) == "/" then
      seen = true
      if pid ~= own then
        local path = unescaped(value)
        out[#out + 1] = { pid = pid, path = path, dev = dev, ino = ino }
        -- A control byte is printed as `^` and the character 64 past it, the same as those two characters: held by both.
        local control = path:gsub("%^([@-_])", function(letter: string): string
          return string.char((letter:byte() or 0) ~ 64)
        end)
        if control ~= path then out[#out + 1] = { pid = pid, path = control } end
      end
    end
  end
  if not seen then return nil end
  return out
end

--- What the live processes but this one run, stand in and have open: a tool left running for weeks reads its modules
--- from its build directory, and starts its children from its core. Nil where that cannot be told. Linux tells by
--- `procs` ([`holders.of_proc`]), macOS by lsof(8), of this user's processes.
function host_holders.all(procs?: string): {holders.Holder}?
  local own = sys.getpid()
  local host, _ = sys.uname()
  if procs == nil and host ~= nil and host.sysname == "Darwin" then
    -- It exits 1 where it could not tell of any one file, so its status says nothing. Started in `/`, so that it is
    -- itself no holder of the directory this process stands in.
    local asked, _ = Child.run({ "/usr/sbin/lsof", "-w", "-n", "-P", "-u", tostring(sys.getuid()), "-F", "pnDi" },
      { cwd = "/", stdin = "null", stdout = "capture", stderr = "null", timeout_ns = Clock.seconds(10),
        capture_limit = 64 * 1024 * 1024 })
    if asked == nil or asked.signal ~= nil or asked.timed_out or asked.truncated then return nil end
    return host_holders.of_lsof(asked.stdout or "", own)
  end
  return holders.of_proc(procs)
end

--- One pass's question of what processes hold, not asked yet.
function host_holders.asker(procs?: string): host_holders.Asker
  return { procs = procs, took_ns = 0, asked = false }
end

--- The answer to `asker` ([`host_holders.all`]), asked for the first time or as it was then.
function host_holders.held(asker: host_holders.Asker): {holders.Holder}?
  if not asker.asked then
    local started = Clock.monotonic_ns()
    asker.asked = true
    asker.holders = host_holders.all(asker.procs)
    asker.took_ns = Clock.monotonic_ns() - started
  end
  return asker.holders
end

return host_holders
