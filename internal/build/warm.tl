--- Work a process does once and keeps, which a forking test worker does ahead of its fork, so each of its copies
--- has it where each would do it again ([`internal.build.test_worker`]'s `fork_tests`).
---
--- A module that keeps such work for its process (a digest of the binary's database, a parse every build shares)
--- names it here when it loads. The worker runs what the modules of a test's closure named, after the test's module
--- loads and before it forks, and only where the closure loaded this module: work no module of the closure names is
--- not done. Each is to give the same result run there as run in a copy, which is what keeping it a process means.

local record warm
  --- Names `work` to do ahead of a fork. A module that loads twice in a process names its work again; it runs once
  --- for each, which a module that keeps its result does not mind.
  add: function(work: function())

  --- Does the work each module named, in the order they named it, and then what a module the work loaded named.
  run: function()
end

local record Named
  works: mut {function()}
end

local named: Named = { works = {} }

function warm.add(work: function())
  named.works[#named.works + 1] = work
end

function warm.run()
  -- Read to the end each time round: a work that loads a module adds that module's work behind it.
  local i = 1
  local work = named.works[i]
  while work ~= nil do
    -- Work that fails here is not this load's failure: a copy that needs it does it again and fails there, in the
    -- test that needs it, and a test that does not goes on.
    local _, _ = pcall(work)
    i = i + 1
    work = named.works[i]
  end
end

return warm
