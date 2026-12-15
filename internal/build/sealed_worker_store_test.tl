--- A module that declares `store` reads the whole program, which a worker
--- that does not is given a sealed database of its closure in place of
--- (internal/build/sealed_worker_test.tl): its key holds the projection by its
--- contents.
local Store = require("cosmic.store")
local Test = require("cosmic.test")

-- Declared on purpose: this test asserts what `store` gives.
Test.policy{ grants = { { path = "o/cosmic.db", letters = "r" } } }

local function test_the_whole_program_is_read()
  assert(Store.source("cosmic.zip"))
  assert(Store.bytecode("internal.build.writer"))
  assert(#assert(Store.requires("internal.build.writer")) > 0)
end
