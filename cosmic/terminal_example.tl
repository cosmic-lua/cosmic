--- Worked examples for [`cosmic.terminal`], shown by `cosmic docs` under the symbol each one demonstrates and run by
--- `cosmic test` like any other test. See doc/design.md's `examples` table.

local Terminal = require("cosmic.terminal")

local record Example
end

--- Asks for a token and prints a summary without the token itself. When stdin is not a terminal, reads the token from
--- a line of stdin.
function Example.secret()
  local token, why = Terminal.secret("Token of the server: ")
  if token == nil then
    print("no token: " .. why.message)
    return
  end
  print("a token of " .. tostring(#token) .. " characters")
end

return Example
