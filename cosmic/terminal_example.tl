--- Worked examples for [`cosmic.terminal`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table.

local Terminal = require("cosmic.terminal")

local record Example
end

--- A program that needs a token asks for it, and tells what it does with it without the token itself. Where stdin is no
--- terminal, the token is a line of stdin.
function Example.secret()
  local token, why = Terminal.secret("Token of the server: ")
  if token == nil then
    print("no token: " .. why.message)
    return
  end
  print("a token of " .. tostring(#token) .. " characters")
end

return Example
