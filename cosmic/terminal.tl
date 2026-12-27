--- @public
--- What a program asks of the person at its terminal.
---
--- [`Terminal.secret`] asks for a key, a password or a token, and shows nothing of what is typed. So the secret is not in
--- the terminal's text, nor in the history of a shell, and an agent that reads either does not find it. `read -s NAME`
--- does the same in a script of `cosmic sh`.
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

--- The line that the person types after `question`, which stands on stderr. Backspace, Ctrl-U and Ctrl-C work as they do
--- in any line of the terminal, and Ctrl-D on an empty line ends the input. The end of the input is a failure of the kind
--- "closed". A terminal keeps no more than 4095 bytes of a line, on macOS 1024: a longer secret comes from a pipe.
---
--- Where stdin is no terminal, this takes one line of it and asks nothing, so a script can give the secret:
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
