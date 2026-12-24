--- The network relay's process for a policy with a `credential` grant:
--- [`internal.cosmic.relay_main`], and what puts a secret in
--- ([`internal.cosmic.relay_credential`]). It is a main of its own so that
--- the relay of any other policy carries no HTTP client.

local Credential = require("internal.cosmic.relay_credential")
local serve = require("internal.cosmic.relay_main")

--- [`internal.cosmic.relay_main`]'s, given the exchange.
--- @param args {string} The command line, which carries nothing
--- @return integer The exit status
local function main(args: {string}): integer
  return serve(args, Credential.exchange)
end

return main
