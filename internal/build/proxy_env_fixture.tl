--- Sets the environment variables that name a proxy, for the tests of what reads them.

local Env = require("cosmic.env")

local record proxy_env_fixture
end

--- Every variable that names a proxy, or the hosts that need none.
local VARIABLES <const> = { "http_proxy", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY", "no_proxy", "NO_PROXY" }

--- Runs `call` with the variables of `set` alone naming proxies.
function proxy_env_fixture.with(set: {string:string}, call: function(), from?: integer)
  local name = VARIABLES[from or 1]
  if name == nil then
    call()
    return
  end
  assert(Env.with(name, set[name], function() proxy_env_fixture.with(set, call, (from or 1) + 1) end))
end

return proxy_env_fixture
