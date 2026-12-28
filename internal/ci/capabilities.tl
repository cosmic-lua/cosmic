--- Reads from capabilities.json beside this module the host requirements (`requires` names from
--- internal/build/host_names.tl) promised by each CI leg, keyed by ci.yml's COSMIC_WORKER name. The driver gives
--- every suite its leg's list as COSMIC_TEST_PROMISES and the leg name as COSMIC_TEST_LEG
--- (internal.ci.orchestration's `promise`). That run fails any module whose promised requirement is absent. A module
--- may not require a name that no leg promises, such as `program:make` or `nest`
--- (internal/build/tree_checks/build.tl's `promises`): that module would run nowhere. Add a new requirement to a leg
--- whose image has it in the change that first requires it.
---
--- The data lives in its own file: internal/build/tree_checks/build.tl, which cannot require a module of
--- internal/ci/, reads capabilities.json too.
---
--- - Every leg's image or runner has the shell at /bin/sh. The Linux leg images (using busybox on alpine) have cat at
---   /bin/cat. The macOS leg also has /bin/cat but does not promise it: the tests that run cat need a sandbox.
--- - `path:/usr/bin/env` and `path:/etc/passwd` are files present on every leg, required by tests that read or start
---   system paths. /usr/bin/env stands for /usr: a directory is not a file a policy grants.
--- - Every Linux leg's kernel (an Ubuntu 24.04 runner) lists a process's children in /proc via CONFIG_PROC_CHILDREN.
--- - Every Linux leg supports Landlock, and the bare `landlock` (ABI 1 or later) is promised. A change that first
---   requires a later ABI promises `landlock:N`, and a leg whose kernel has an older ABI fails and reports the ABI it
---   has.
--- - Every leg boots every core (`-Dboot-cores=all`, internal.ci.orchestration), so modules that need a tool from the
---   portable programs run on all legs (`all_cores`).
--- - That boot builds each core with the pinned zig, installing zig in the zig cache, so every Linux leg's checks of
---   the core's C can run it (`pinned_zig`).
--- - Every leg's runner has at least two processors (a hosted runner's minimum), so a build forks copies of the
---   process (`processors`).
--- - The checked leg's core is the checked build, whose instruments are used by tests requiring `checked`. The leg's
---   run fails those tests if they skip.
--- - tailnet-interop is tailnet-interop.yml's job, not a platform leg. It starts headscale and Go peers on its
---   container's loopback, sets COSMIC_TAILNET_INTEROP for cosmic/tailnet/interop_test.tl, and provides a kernel
---   WireGuard interface with COSMIC_WIREGUARD_INTEROP for cosmic/wireguard/interop_test.tl. It passes this promise
---   list itself to its held, unsandboxed `cosmic test`.
--- - browser is a step of js.yml's `js` job, whose runner has Chrome. It sets COSMIC_BROWSER to Chrome for
---   cosmic/browser_test.tl and passes this promise list itself to its held, unsandboxed `cosmic test`.
--- - No leg promises `portable`. The portable suite, which alone must run a portable artifact, adds `portable` to its
---   leg's list (internal.ci.orchestration's `portable_promise`).
local DataPath = require("internal.ci.data_path")
local Fs = require("cosmic.fs")
local Shape = require("cosmic.shape")

--- What capabilities.json holds.
local record Data
  legs: {string:{string}}
end
local DATA <const> = Shape.record_of("Data")

local record Capabilities
  --- Returns the requirements each leg promises, by leg name. Raises if the data cannot be read.
  legs: function(): {string:{string}}
end

--- The file's data once it has been read.
local record Read
  mut data?: Data
end

local read: Read = {}

function Capabilities.legs(): {string:{string}}
  local held = read.data
  if held ~= nil then return held.legs end
  local path = DataPath.of("capabilities.json")
  local text, why = Fs.read(path)
  assert(text ~= nil, why)
  local decoded, trouble = DATA:decode_into(text)
  assert(decoded ~= nil, path .. ": " .. tostring(trouble))
  read.data = decoded
  return decoded.legs
end

return Capabilities
