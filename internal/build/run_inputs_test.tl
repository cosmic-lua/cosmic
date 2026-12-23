--- Proves the digest a last good run is kept by moves with each thing a build reads of a `derived` row, whose rows the
--- `inputs` view holds beside those of `files`.
local run_inputs = require("internal.build.run_inputs")
local work = require("internal.build.work")

local function test_each_part_of_a_derived_row_moves_the_digest(root: string)
  local handle = assert(work.open(root))
  local db = handle.db
  assert(db:run("INSERT INTO derived (file, path, kind, origin, from_hash, source, source_hash) " ..
      "VALUES ('doc/a.md', 'doc.a_test', 'test', 'doctest', 'h', 'return 1', 's')"))
  local before = assert(run_inputs.digest(db))
  assert(assert(run_inputs.digest(db)) == before, "the same rows have two digests")
  for _, column in ipairs({ "file", "path", "kind", "origin", "source_hash" }) do
    assert(db:run("SAVEPOINT moved"))
    assert(db:run("UPDATE derived SET " .. column .. " = " .. column .. " || 'x'"))
    assert(assert(run_inputs.digest(db)) ~= before, "a derived row's " .. column .. " does not move the digest")
    assert(db:run("ROLLBACK TO moved"))
    assert(db:run("RELEASE moved"))
  end
  assert(assert(run_inputs.digest(db)) == before)
  work.close(handle)
end
