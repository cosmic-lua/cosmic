--- Describes the policy and extra inputs that a test module declares beyond its default inputs. A module declares
--- these with `policy` from [`cosmic.test`], typed as [`Needs`], and a sandboxed worker enforces them on each test
--- (see [`internal.build.test_inputs`]).
---
---     local Test = require("cosmic.test")
---     Test.policy {
---       grants = { { path = "vendor/cacert/", letters = "r" } },
---       env = { "PATH" },
---     }
---
--- A test's default inputs are its module's import closure as source files, every fuzz corpus (`testdata/fuzz/`) when
--- that closure includes [`cosmic.fuzz`], and a pinned environment. The module declares the rest.
---
--- The build reads the call from source without running the module ([`internal.build.syntax_analyzer`]). It must be a
--- single top-level statement in a test or example module, called on the `local` name bound to
--- `require("cosmic.test")`, with one table literal whose values are all written out. An alias
--- (`local policy = Test.policy`) is refused instead of followed. Any call the build cannot read this way fails the
--- build and reports its line: an unknown field, a computed value, a path that climbs, a second call, a call inside a
--- function, or a call in a non-test module. A module's declaration applies to each of its tests.
---
--- When the module runs, the worker checks the runtime declaration against what the build read
--- ([`internal.build.test_worker`]). A declaration that the build did not see, or saw differently, fails the module's
--- load.
---
--- A doc guide's examples cannot `require` before the first block. Instead, the doc declares its examples' policy on
--- a standalone line outside any fence, which renders as nothing: `<!-- policy: env = { "A" } -->` (doc/writing.md).
--- [`internal.build.doctest`] turns that line into the call.

local type Test = require("cosmic.test")

local record inputs
  --- The declaration, as [`cosmic.test`] types it.
  type Needs = Test.Needs
end

return inputs
