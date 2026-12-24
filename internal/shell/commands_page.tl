--- `less` and `more`, and commands that stand for a verb of `cosmic` or ask the system.

local Commands = require("internal.shell.command")
local Flow = require("internal.shell.flow")
local Machine = require("internal.shell.machine")
local Pattern = require("internal.shell.pattern")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")

local type Command = Commands.Command

--- Shows text a page at a time, and reads a line between two: Enter goes on, `q` ends, `/text` finds, `b` goes back.
local function less(command: Command): integer
  local options = command:options("NSRFXeEiIsGmM", {})
  local width = command:columns()
  if width == nil then
    command:each(options.words, function(input: Commands.Input, _: string)
      while true do
        local text = input:read()
        if text == false then return end
        command.out:write(text)
        Flow.breathe()
      end
    end)
    return command.status
  end
  -- The system's own pager draws on the whole screen, which this one does not.
  if not Machine.in_wasm() then
    local own, _ = Proc.find(command.name, command.host:get("PATH") or "")
    local words: mut {string} = { own or "" }
    for _, word in ipairs(command.args) do
      words[#words + 1] = word
    end
    if own ~= nil then return command.host:start(words, {}) end
  end
  local lines: mut {string} = {}
  command:each(options.words, function(input: Commands.Input, _: string)
    while true do
      local line, _ = input:line()
      if line == false then return end
      lines[#lines + 1] = line
      Flow.breathe()
    end
  end)
  -- What it shows may have come by its input, so what is typed comes from the terminal itself.
  local keys: Commands.Input = command.input
  if #options.words == 0 then
    local open = command:begin("/dev/tty")
    if open == nil or open.input == nil then return command.status end
    keys = open.input!
  end
  local said = math.tointeger(tonumber(command.host:get("LINES") or ""))
  local size: sys.WindowSize? = nil
  if said == nil and not Machine.in_wasm() then
    local found, _ = sys.winsize(1)
    size = found
  end
  local rows = math.max(3, (said or (if size ~= nil and size.rows > 0 then size.rows else 24 end)) - 1)
  local at = 1
  local find: string? = nil
  while true do
    local left = rows
    local first = at
    while at <= #lines and left > 0 do
      local line = lines[at] or ""
      left = left - math.max(1, ((utf8.len(line) or #line) + width - 1) // width)
      if left < 0 and at > first then break end
      command.out:write((if options:has("N") then string.format("%6d  ", at) else "" end) .. line .. "\n")
      at = at + 1
    end
    if at > #lines and first == 1 then return command.status end
    command.out:flush()
    command.err:write(if at > #lines then "(end; q to leave) " else string.format("--%d%%-- ", ((at - 1) * 100) // #lines) end)
    command.err:flush()
    local key = keys:line()
    if key == false or key:find("^%s*[qQ]") ~= nil then return command.status end
    if key:sub(1, 1) == "/" or key == "n" then
      if key ~= "/" and key ~= "n" then find = key:sub(2) end
      local pattern, why = Pattern.compile(find or "", false, "")
      if pattern == nil then
        command:say(why.message)
      else
        local found: integer? = nil
        for i = first + 1, #lines do
          if found == nil and pattern:test(lines[i] or "") then found = i end
        end
        if found ~= nil then
          at = found
        else
          command.out:write("(not found)\n")
          at = first
        end
      end
    elseif key == "b" then
      at = math.max(1, first - rows)
    elseif key == "g" then
      at = 1
    elseif key == "G" then
      at = math.max(1, #lines - rows + 1)
    elseif key:find("^%d+$") ~= nil then
      at = math.max(1, math.min(#lines, math.tointeger(tonumber(key)) or 1))
    elseif at > #lines then
      return command.status
    end
  end
end

--- `wget`, by `cosmic fetch`.
local function wget(command: Command): integer
  local options = command:options("qO:cP:T:S", { quiet = "q", ["output-document"] = "O", ["directory-prefix"] = "P", ["no-verbose"] = "q" })
  if #options.words == 0 then command:misused("give an address") end
  for _, word in ipairs(options.words) do
    local url = if word:find("^%w+://") ~= nil then word else "http://" .. word end
    local name = options.values["O"]
    if name == nil then
      local path = url:gsub("^%w+://", ""):gsub("[?#].*$", "")
      name = path:match("/([^/]+)$") or "index.html"
      if options.values["P"] ~= nil then name = command:join(options.values["P"]!, name) end
      if command:stat(name) ~= nil then
        command:stop(name .. ": there is one already; -O NAME gives another name")
      end
    end
    local status = command.host:start({ "cosmic", "fetch", "-o", name, url }, {})
    if status ~= 0 then return status end
    if name ~= "-" and not options:has("q") then command.err:write("saved as " .. name .. "\n") end
  end
  return command.status
end

local Page: Commands.Applets = {
  less = { usage = "[-N] [FILE]...", about = "show text a page at a time: Enter goes on, b back, /TEXT finds, q ends", run = less },
  more = { usage = "[FILE]...", about = "show text a page at a time: Enter goes on, q ends", run = less },
  wget = { usage = "[-q] [-O FILE] URL...", about = "save what an address has; `cosmic fetch` does more", run = wget },
}

return Page
