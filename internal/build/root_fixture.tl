--- The root a raw sandboxed start is given (`spawn`'s `unveil`), written as a test names it: the paths a child reads,
--- the ones it changes, the ones it has at another name, and a /tmp of its own. A program outside the core's own tests
--- is held by a policy ([`cosmic.child`]'s `policy`), never by a root alone. Test support.

local type raw_process = require("internal.cosmic.process")

local record root_fixture
  --- What a root holds beside a /tmp of its own, of a mebibyte.
  record Paths
    --- The files and directories it shows read-only, each at its own name.
    reads: {string}
    --- The ones its program may change.
    writes?: {string}
    --- Of those paths, the ones shown at another name, by path.
    at?: {string:string}
    --- What it shows besides, as the start takes it.
    binds?: {raw_process.Bind}
    --- Whether it has no /tmp of its own.
    bare?: boolean
  end

  --- The root that holds `paths`.
  of: function(paths: root_fixture.Paths): raw_process.Unveil
end

function root_fixture.of(paths: root_fixture.Paths): raw_process.Unveil
  local binds: mut {raw_process.Bind} = {}
  local at = paths.at or {}
  for _, path in ipairs(paths.reads) do
    binds[#binds + 1] = { path = path, at = at[path], idmap = false }
  end
  for _, path in ipairs(paths.writes or {}) do
    binds[#binds + 1] = { path = path, at = at[path], writable = true, idmap = false }
  end
  for _, bind in ipairs(paths.binds or {}) do
    binds[#binds + 1] = bind
  end
  return { binds = binds, tmp = if paths.bare == true then nil else 1 << 20 end }
end

return root_fixture
