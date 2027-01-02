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
local Proc = require("cosmic.proc")
local Signal = require("cosmic.signal")
local Unseen = require("internal.cosmic.unseen")
local Wasm = require("internal.cosmic.wasm")

local record Terminal
end

--- What a terminal puts before and after the text of a paste, once it is asked to.
local PASTE <const>, PASTED <const> = "\27[200~", "\27[201~"

--- Returns the secret in `typed`, the lines so far, or nil if they end inside a paste. A line break in a paste comes from the
--- copy, as where a narrow terminal split a long token, so it goes, with the blanks around it.
local function whole(typed: string): string?
  local out, at = "", 1
  while true do
    local first, last = typed:find(PASTE, at, true)
    if first == nil then return out .. typed:sub(at) end
    local stop, past = typed:find(PASTED, last! + 1, true)
    if stop == nil then return nil end
    local text = typed:sub(last! + 1, stop - 1):gsub("[ \t]*[\r\n][ \t\r\n]*", "")
    out = out .. typed:sub(at, first - 1) .. text
    at = past! + 1
  end
end

--- Writes `question` to stderr and returns the line the person types. Backspace, Ctrl-U and Ctrl-C work as usual in a
--- terminal, and Ctrl-D on an empty line ends the input. End of input fails with kind "closed". A terminal holds at
--- most 4095 bytes per line (1024 on macOS). Pipe longer secrets instead. A paste of more than one line is one secret,
--- without the line breaks, if the terminal marks a paste, as most do.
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
  local marks = held.terminal and not Wasm.here and Proc.tty(Fs.stderr.fd)
  local _ <close> = Defer.new(function()
    if marks then local _, _ = Fs.stderr:write("\27[?2004l") end
  end)
  if held.terminal then
    local asked, broken = Fs.stderr:write((if marks then "\27[?2004h" else "" end) .. question)
    if asked == nil then return nil, broken end
  end
  local line: mut {string} = {}
  while true do
    local key, lost = held:byte(guard)
    if key == nil then return nil, lost end
    local secret = if key == "\n" or key == false then (if marks then whole(table.concat(line)) else table.concat(line) end) else nil end
    if key == false or secret ~= nil then
      -- The Enter was not shown either.
      if held.terminal then local _, _ = Fs.stderr:write("\n") end
      if key == false and #line == 0 then
        return nil, Failure.closed("the input ended before a line was typed")
      end
      return secret or table.concat(line)
    end
    line[#line + 1] = key
  end
end

return Terminal
