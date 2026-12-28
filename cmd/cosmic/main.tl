--- The binary's main entry point. [`cmd.cosmic.dispatch`] runs the command line, except for a test worker
--- (`cosmic test --worker` or `--worker-no-tool`), which [`internal.build.test`] starts and
--- [`internal.build.test_worker`] runs. A worker is handled here ahead of dispatch because what a worker loads is in
--- every sandboxed test's key (internal/build/test_worker.tl's [`worker.loads`]). Loading dispatch and what only
--- dispatch requires would re-run every test on every edit to dispatch. Each module is therefore required only on the
--- path that runs it.
---
--- The probe of whether a worker can be sandboxed (`cosmic test --sandbox-probe <restriction>`, started once per run
--- by [`internal.build.test_sandbox_probe`]'s `available`) is handled here too. Every `cosmic test` waits for it, and
--- it needs only [`internal.build.test_hold`], whereas dispatch's `-e` would load the checker to type a chunk.
---
--- The node of a desktop in a browser tab (`cosmic desktop --node`, [`cmd.cosmic.tabos.main`]) is handled here too.
--- Its page starts it from cosmic's own database (cmd/cosmic/static/desktop/worker.js). The page waits for what
--- startup reads.

--- Runs the command line and returns its exit code. `argv` is the
--- command line, the verb at slot 1.
local function main(argv: {string}): integer
  local mode = argv[2]
  if argv[1] == "test" and (mode == "--worker" or mode == "--worker-no-tool") then
    -- Never stale-checked or rebuilt, since the run that started it
    -- already was.
    return require("internal.build.test_worker").run(argv)
  end
  if argv[1] == "test" and mode == "--sandbox-probe" then
    local hold = argv[3]
    local Fs = require("cosmic.fs")
    if hold == nil or argv[4] ~= nil then
      local _, _ = Fs.stderr:write("usage: cosmic test --sandbox-probe <restriction>\n")
      return 2
    end
    -- As a worker whose test does not declare `tool` holds itself.
    local ok, why = require("internal.build.test_hold").restrict(hold, {})
    if not ok then
      local _, _ = Fs.stderr:write(why .. "\n")
      return 1
    end
    return 0
  end
  if argv[1] == "desktop" and mode == "--node" and argv[3] == nil then
    return require("cmd.cosmic.tabos.main")(argv)
  end
  return require("cmd.cosmic.dispatch").main(argv)
end

return main
