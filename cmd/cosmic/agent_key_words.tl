--- Prompts and messages for `cosmic agent key` ([`cmd.cosmic.agent`]).

local Keys = require("cosmic.agent.keys")

local record AgentKeyWords
  --- Message printed when a key is forgotten.
  FORGOTTEN: string
  --- Error message when the command names no known provider.
  WANTS: string
  NONE_GIVEN: string
  --- Message shown after the URL where you enter the sign-in code.
  WAITS: string
end

AgentKeyWords.FORGOTTEN = "Forgotten.\n"
AgentKeyWords.WANTS = "key: expected one of " .. table.concat(Keys.PROVIDERS, ", ") .. ", github, or a host such as api.example.com; cosmic prompts for the key so it stays out of shell history"
AgentKeyWords.NONE_GIVEN = "key: no key was given"
AgentKeyWords.WAITS = "\nWaiting until you finish. Press Ctrl-C to cancel."

--- Returns one list line for `name`. `state` says where the key is, or "" for none.
function AgentKeyWords.row(name: string, state: string): string
  return name .. ": " .. (if state == "" then "none" else state end) .. "\n"
end

--- Returns the prompt for `provider`'s key. If given, `url` is the sign-in page.
function AgentKeyWords.question(provider: string, url?: string): string
  if url ~= nil then
    return "To sign in, open this page and paste the code it gives. Or paste an API key.\n\n  " .. url ..
      "\n\nWhat you paste is hidden. Then press Enter:"
  end
  return "Paste the API key for " .. provider .. ", which is not shown, then Enter:"
end

--- Returns the prompt for sign-in `code`, before the address where you enter it.
function AgentKeyWords.code(code: string): string
  return "Enter the code " .. code .. " at "
end

--- Returns the confirmation message after storing the key for `provider` in `place`.
function AgentKeyWords.kept(provider: string, place: string): string
  return "Kept in " .. place .. ". It is sent only to " .. provider .. ". The agent's sandboxed tools cannot read it.\n"
end

--- Returns the refusal message when `name` has a key.
function AgentKeyWords.there(name: string): string
  return "key: " .. name .. " has a key already: run cosmic agent key " .. name .. " --clear to forget it first"
end

--- Returns the refusal message for `fault`.
function AgentKeyWords.refused(fault: string): string
  return "key: " .. fault .. "; nothing is kept"
end

return AgentKeyWords
