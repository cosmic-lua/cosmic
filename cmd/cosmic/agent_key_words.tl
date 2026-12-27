--- What `cosmic agent key` asks and says, the same where a file keeps the keys ([`cmd.cosmic.agent`]) and where the desktop does
--- ([`cmd.cosmic.tabos.commands`]).

local Keys = require("cosmic.agent.keys")

local record AgentKeyWords
  --- What a key that is forgotten ends with.
  FORGOTTEN: string
  --- Why a line with no provider that there is one of is refused.
  WANTS: string
  NONE_GIVEN: string
  --- What follows the address where the code of a sign-in is entered.
  WAITS: string
end

AgentKeyWords.FORGOTTEN = "Forgotten.\n"
AgentKeyWords.WANTS = "key: want one of " .. table.concat(Keys.PROVIDERS, ", ") .. ", github; the key itself is asked for, so that no history holds it"
AgentKeyWords.NONE_GIVEN = "key: no key was given"
AgentKeyWords.WAITS = "\nThis waits until you have. Ctrl-C ends it."

--- A line of the list: `state` says where the key of `name` is, "" for none.
function AgentKeyWords.row(name: string, state: string): string
  return name .. ": " .. (if state == "" then "none" else state end) .. "\n"
end

--- What is said before the key of `provider` is typed; `url` is the page to sign in at, where there is one.
function AgentKeyWords.question(provider: string, url?: string): string
  if url ~= nil then
    return "To sign in, open this page and paste the code it gives. Or paste an API key.\n\n  " .. url ..
      "\n\nWhat you paste is not shown. Then Enter:"
  end
  return "Paste the API key of " .. provider .. ", which is not shown, then Enter:"
end

--- What is said of the `code` of a sign-in, before the address where it is entered.
function AgentKeyWords.code(code: string): string
  return "Enter the code " .. code .. " at "
end

--- What is said once the key of `provider` is kept in `place`.
function AgentKeyWords.kept(provider: string, place: string): string
  return "Kept in " .. place .. ". It goes to " .. provider .. " alone. The agent's sandboxed tools cannot read it.\n"
end

--- Why a key is refused, for `fault`.
function AgentKeyWords.refused(fault: string): string
  return "key: " .. fault .. "; nothing is kept"
end

return AgentKeyWords
