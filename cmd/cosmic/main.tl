--- The binary's main: [`cmd.cosmic.dispatch`] runs the command line, but for
--- one test's worker (`cosmic test --worker` or `--worker-no-tool`),
--- which [`internal.build.test`] starts and [`internal.build.test_worker`] runs. A worker
--- comes here first, ahead of dispatch, since what a worker loads is
--- in every sandboxed test's key (internal/build/test_worker.tl's
--- [`worker.loads`]): dispatch, and what only it requires, would run
--- every test again on every edit to it. So each is required only on
--- the way that runs it.
---
--- The probe of whether a worker can be sandboxed (`cosmic test
--- --sandbox-probe <restriction>`, started by [`internal.build.test_sandbox_probe`]'s
--- `available` once a run) comes here too: every `cosmic test` waits for
--- it, and it needs [`internal.build.test_hold`] alone, where dispatch's `-e` would
--- load the checker to type a chunk.
---
--- So does the node of a desktop in a browser tab (`cosmic desktop --node`, [`cmd.cosmic.tabos.main`]), which its page
--- starts from the database of cosmic itself (cmd/cosmic/static/desktop/worker.js): the page waits for what a start reads.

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
