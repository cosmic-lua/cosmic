--- @public
--- What a program asks of the person at its terminal.
---
--- [`Terminal.secret`] asks for a key, a password or a token without showing what is typed. The secret stays out of
--- the terminal's text and shell history, so an agent that reads either does not find it. `read -s NAME` does the
--- same in a `cosmic sh` script.
---
---     local token = Terminal.secret("Token of the server: ")!

local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Signal = require("cosmic.signal")
local Unseen = require("internal.cosmic.unseen")
local Wasm = require("internal.cosmic.wasm")

local record Terminal
end

--- Writes `question` to stderr and returns the line the person types. Backspace, Ctrl-U and Ctrl-C work as usual in a
--- terminal, and Ctrl-D on an empty line ends the input. End of input fails with kind "closed". A terminal holds at
--- most 4095 bytes per line (1024 on macOS). Pipe longer secrets instead.
---
--- When stdin is not a terminal, reads one line from stdin without asking, so a script can pass the secret:
--- `pass show server | cosmic deploy.tl`.
function Terminal.secret(question: string): (string) | (nil, Failure)
  -- A signal acts once the terminal is as it was.
  local guard: Signal.Guard? = nil
  if not Wasm.here then
    local opened, unguarded = Signal.guard()
    if opened == nil then return nil, unguarded end
    guard = opened
  end
  local _ <close> = Defer.new(function()
    if guard ~= nil then local _, _ = guard:close() end
  end)
  local held, why = Unseen.hold(Fs.stdin.fd)
  if held == nil then return nil, why end
  local _ <close> = held
  if held.terminal then
    local asked, broken = Fs.stderr:write(question)
    if asked == nil then return nil, broken end
  end
  local line: mut {string} = {}
  while true do
    local key, lost = held:byte(guard)
    if key == nil then return nil, lost end
    if key == "\n" or key == false then
      -- The Enter was not shown either.
      if held.terminal then local _, _ = Fs.stderr:write("\n") end
      if key == false and #line == 0 then
        return nil, Failure.closed("the input ended before a line was typed")
      end
      return table.concat(line)
    end
    line[#line + 1] = key
  end
end

return Terminal
