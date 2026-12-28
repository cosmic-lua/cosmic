-- The declarations of the bindings of C, for the tests that check a tree in memory. Test support.

local Fs = require("cosmic.fs")
local GenSyscalls = require("internal.build.gen_syscalls")

local record bindings_fixture
end

--- The declarations of the bindings of C ([`cosmic.sys`], the raw process and socket tables), written from the headers under
--- `root` as the build derives them, as the entries [`lang.tree_program`]'s `index` takes: the file they stand
--- for, the text, the module, and the header it is told under; none where the tree has no header.
function bindings_fixture.of(root: string): {{string}}
  local out: mut {{string}} = {}
  for _, derivation in ipairs(GenSyscalls.targets) do
    local header, _ = Fs.read(root .. "/" .. derivation.target.header)
    if header ~= nil then
      local text, _ = GenSyscalls.declaration(header, derivation.target)
      if text ~= nil then
        out[#out + 1] = { (derivation.path:gsub("%.", "/")) .. ".d.tl", text, derivation.path, derivation.target.header }
      end
    end
  end
  return out
end

return bindings_fixture
