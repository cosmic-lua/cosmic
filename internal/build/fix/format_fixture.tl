--- A layouter for the tests of [`internal.build.fix.format`]. Test support.

local Ast = require("lang.ast")
local Format = require("internal.build.fix.format")

local record format_fixture
end

--- A layout that is `laid`, whatever the source: the seam of [`internal.build.fix.format`] for a layout that is faulty.
function format_fixture.giving(laid: string): Format.Layouter
  return function(_source: string, _name: string, _dialect?: Ast.Dialect): string, string
    return laid, ""
  end
end

return format_fixture
