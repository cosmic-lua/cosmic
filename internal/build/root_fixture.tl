--- Builds a sandbox root (`spawn`'s `unveil`) from test path lists: paths the child reads, paths it writes, paths
--- mapped to another path, and a private /tmp. Programs outside the core tests use a policy ([`cosmic.child`]'s
--- `policy`), never a root alone. Test support.

local type raw_process = require("internal.cosmic.process")

local record root_fixture
  --- Paths exposed in a sandbox root, in addition to its own one-mebibyte /tmp.
  record Paths
    --- Files and directories exposed read-only, each at its own path.
    reads: {string}
    --- Files and directories the child may write to.
    writes?: {string}
    --- Map from source path to target path for paths exposed under another path.
    at?: {string:string}
    --- Additional bind entries in the raw form accepted by the start call.
    binds?: {raw_process.Bind}
    --- If true, omits the private /tmp.
    bare?: boolean
  end

  --- Returns a sandbox root containing `paths`.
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
