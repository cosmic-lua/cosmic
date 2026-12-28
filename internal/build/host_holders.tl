--- Queries what live processes on this host hold, once per cache-cleanup pass ([`internal.build.cache_lifetime`],
--- [`internal.build.cache_places`], [`internal.build.launcher_cores`]). Uses [`internal.cosmic.holders`] through
--- `/proc`, or lsof(8) on macOS, which has no `/proc`.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local sys = require("cosmic.sys")
local holders = require("internal.cosmic.holders")

local record host_holders
  --- A lazy query of what live processes hold, run once when a pass first has something to remove
  --- ([`host_holders.held`]).
  record Asker
    --- The `/proc` path to query, if not the system's own.
    procs?: string
    --- How long the query took, in nanoseconds.
    mut took_ns: integer
    mut asked: boolean
    mut holders?: {holders.Holder}
  end
end

--- Unescapes a path printed by lsof(8), except for its control bytes (handled by [`host_holders.of_lsof`]). Decodes
--- `\x` followed by two hex digits, backslash letter escapes, and `\\`.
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

--- Parses the output of `lsof -F pnDi` in `text` and returns what processes other than `own` hold. Each line starts
--- with a field letter: `p` for the process, then `f`, `D`, `i`, and `n` for each file. Returns nil if `text` lists
--- no files.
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
        -- lsof prints a control byte as `^` followed by the character 64 past it, which is indistinguishable from
        -- those two literal characters, so record both paths.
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

--- Returns the executables, working directories, and open files held by live processes other than this one. A tool
--- left running for weeks reads its modules from its build directory and starts children from its core. On Linux,
--- reads `procs` ([`holders.of_proc`]); on macOS, runs lsof(8) for this user's processes. Returns nil if this cannot
--- be determined.
function host_holders.all(procs?: string): {holders.Holder}?
  local own = sys.getpid()
  local host, _ = sys.uname()
  if procs == nil and host ~= nil and host.sysname == "Darwin" then
    -- lsof exits 1 if there is even one file it cannot inspect, so its exit status is ignored. Start it in `/` so it
    -- does not hold this process's working directory.
    local asked, _ = Child.run({ "/usr/sbin/lsof", "-w", "-n", "-P", "-u", tostring(sys.getuid()), "-F", "pnDi" },
      { cwd = "/", stdin = "null", stdout = "capture", stderr = "null", timeout_ns = Clock.seconds(10),
        capture_limit = 64 * 1024 * 1024 })
    if asked == nil or asked.signal ~= nil or asked.timed_out or asked.truncated then return nil end
    return host_holders.of_lsof(asked.stdout or "", own)
  end
  return holders.of_proc(procs)
end

--- Returns a new asker for one pass, not yet queried.
function host_holders.asker(procs?: string): host_holders.Asker
  return { procs = procs, took_ns = 0, asked = false }
end

--- Returns the holders for `asker` ([`host_holders.all`]), querying on the first call and returning the cached result
--- on later calls.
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
