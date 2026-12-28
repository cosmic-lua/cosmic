--- A layouter for the tests of [`internal.build.fix.format`]. Test support.

local Ast = require("lang.ast")
local Format = require("internal.build.fix.format")

local record format_fixture
end

--- Returns a layouter that always returns `laid`, used to test how [`internal.build.fix.format`] handles a faulty
--- layout.
function format_fixture.giving(laid: string): Format.Layouter
  return function(_source: string, _name: string, _dialect?: Ast.Dialect): string, string
    return laid, ""
  end
end

return format_fixture
