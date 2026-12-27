--- @public
--- What a program asks of the person at its terminal.
---
--- [`Terminal.secret`] asks for a key, a password or a token, and shows nothing of what is typed. So the secret is not in
--- the terminal's text, nor in the history of a shell, and an agent that reads either does not find it. `read -s NAME`
--- does the same in a script of `cosmic sh`.
---
---     local token = Terminal.secret("Token of the server: ")!

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Unseen = require("internal.cosmic.unseen")

local record Terminal
end

--- The line that the person types after `question`, which stands on stderr. Backspace and Ctrl-U work, Ctrl-C does what
--- it does elsewhere, and Ctrl-D on an empty line ends the input. The end of the input is a failure of the kind "closed".
---
--- Where stdin is no terminal, this takes one line of it and asks nothing, so a script can give the secret:
--- `pass show server | cosmic deploy.tl`.
function Terminal.secret(question: string): (string) | (nil, Failure)
  local held, why = Unseen.hold(Fs.stdin.fd)
  if held == nil then return nil, why end
  local _ <close> = held
  if held.terminal then
    local asked, broken = Fs.stderr:write(question)
    if asked == nil then return nil, broken end
  end
  local line, lost = held:read()
  if line == nil then return nil, lost end
  -- The Enter was not shown either.
  if held.terminal then local _, _ = Fs.stderr:write("\n") end
  if line == false then return nil, Failure.closed("the input ended before a line was typed") end
  return (line:gsub("\n$", ""))
end

return Terminal
