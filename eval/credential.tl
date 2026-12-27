--- What signs an eval's asks in to the Claude API: ANTHROPIC_API_KEY, or the access token in the file
--- ANTHROPIC_AUTH_TOKEN_FILE names, which `cosmic-ci identity-run` (internal/ci/identity.tl) writes anew every few minutes. Each
--- ask is a process of its own, and an identity token signs in one process alone, so federation's own variables would
--- not do.
local Fs = require("cosmic.fs")

local record Credential
  --- The variables that sign one ask, from `env`: `key` where it is not empty, else the token now in the file, read at
  --- each call. Nil and why where there is neither.
  signed: function(env: {string: string}, key: string): ({string: string}) | (nil, string)
end

function Credential.signed(env: {string: string}, key: string): ({string: string}) | (nil, string)
  if key ~= "" then return { ANTHROPIC_API_KEY = key } end
  local file = env["ANTHROPIC_AUTH_TOKEN_FILE"] or ""
  if file == "" then return nil, "set ANTHROPIC_API_KEY or ANTHROPIC_AUTH_TOKEN_FILE" end
  local token, why = Fs.read(file)
  if token == nil then return nil, "ANTHROPIC_AUTH_TOKEN_FILE: " .. tostring(why) end
  if token == "" then return nil, "ANTHROPIC_AUTH_TOKEN_FILE: " .. file .. " is empty" end
  return { ANTHROPIC_AUTH_TOKEN = token }
end

return Credential
