--- Shared helpers for tests of [`cosmic.vector`] and its SQL functions (cosmic/vector_*_test.tl). Test support.

local Number = require("cosmic.number")
local Sqlite = require("cosmic.sqlite")

local record vector_fixture
end

--- Returns an unpacked vector of `dims` numbers drawn from `next_number`.
function vector_fixture.random_vector(next_number: function(): number, dims: integer): mut {number}
  local out: mut {number} = {}
  for _ = 1, dims do
    out[#out + 1] = next_number()
  end
  return out
end

--- Runs `sql` on `db` and returns its error message, failing the test if the query succeeds. `values` holds the
--- statement's parameters.
function vector_fixture.refusal(db: Sqlite.Handle, sql: string, values?: {Sqlite.Value}): string
  local rows, trouble = db:rows(sql, values)
  assert(rows == nil, sql)
  return tostring(trouble)
end

--- The current state of a stream.
local record Seed
  mut state: integer
end

--- Returns a deterministic stream of numbers in [-1, 1) so a failure replays.
function vector_fixture.stream(seed: integer): function(): number
  local held: Seed = { state = seed }
  return function(): number
    held.state = Number.wrapping_add(Number.wrapping_mul(held.state, 6364136223846793005), 1442695040888963407)
    return ((held.state >> 11) % 2000001) / 1000000 - 1
  end
end

return vector_fixture
