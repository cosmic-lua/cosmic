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

--- Writes `question` to stderr and returns the line the person types. Backspace, Ctrl-W, Ctrl-U and Ctrl-C work as usual in a
--- terminal, and Ctrl-D on an empty line ends the input. End of input fails with kind "closed". If stderr is the terminal and
--- the terminal marks a paste, as most do, a paste of more than one line is one secret without the line breaks.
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
  -- Each key as it comes: the terminal's own Backspace would take a part of a mark.
  local held, why = Unseen.hold(Fs.stdin.fd, true)
  if held == nil then return nil, why end
  local _ <close> = held
  local edits = held.terminal and not Wasm.here
  local marks = edits and Proc.tty(Fs.stderr.fd)
  local _ <close> = Defer.new(function()
    if marks then local _, _ = Fs.stderr:write("\27[?2004l") end
  end)
  if held.terminal then
    local asked, broken = Fs.stderr:write((if marks then "\27[?2004h" else "" end) .. question)
    if asked == nil then return nil, broken end
  end
  -- What a person types, and the bytes of any other input.
  local text = ""
  local bytes: mut {string} = {}
  -- Where the paste that has not ended begins in `text`.
  local pasted: integer? = nil
  while true do
    local key, lost = held:byte(guard)
    if key == nil then return nil, lost end
    local ends = key == false or (key == "\4" and edits and pasted == nil and text == "")
    if ends or (key == "\n" and pasted == nil) then
      -- The Enter was not shown either.
      if held.terminal then local _, _ = Fs.stderr:write("\n") end
      text = text .. table.concat(bytes)
      if ends and text == "" then
        return nil, Failure.closed("the input ended before a line was typed")
      end
      return text
    end
    if not edits then
      bytes[#bytes + 1] = tostring(key)
    elseif pasted ~= nil then
      text = text .. tostring(key)
      if text:sub(-#PASTED) == PASTED then
        -- A line break comes from the copy, as where a narrow terminal split a long token.
        text = text:sub(1, pasted - 1) .. text:sub(pasted, -#PASTED - 1):gsub("[ \t]*[\r\n][ \t\r\n]*", "")
        pasted = nil
      end
    elseif key == "\127" or key == "\8" then
      text = text:gsub("[^\128-\191]?[\128-\191]*$", "", 1)
    elseif key == "\23" then
      text = text:gsub("[^ \t]*[ \t]*$", "", 1)
    elseif key == "\21" then
      text = ""
    elseif key ~= "\4" and key ~= "\22" then
      -- Ctrl-V pastes in some terminals, and is no part of a secret.
      text = text .. tostring(key)
      if text:sub(-#PASTE) == PASTE then
        text = text:sub(1, -#PASTE - 1)
        pasted = #text + 1
      end
    end
  end
end

return Terminal
