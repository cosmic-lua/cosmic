--- Whether this program runs as WebAssembly, which is in a web page or in a test's host for one: a system with no
--- processes, users or signals of its own, whose descriptors never block (doc/design.md, "A fourth core").

local sys = require("cosmic.sys")

local record Wasm
  --- Whether it does.
  here: boolean
end

local system, _ = sys.uname()
Wasm.here = system ~= nil and system.sysname == "wasi"

return Wasm
