--- [`internal.build.test_key`]'s `sealing_digest`: a nested run takes the digest of the program's database its
--- starter gave for a file `fstat` said the same of, and hashes the database itself for any other seed.

local Hash = require("cosmic.hash")
local test_key = require("internal.build.test_key")

local function test_a_seed_for_the_same_file_is_taken_and_any_other_hashes_the_database()
  local database = "the program's database"
  local own = Hash.hex_sha256(database)
  local said = "10 20 30 40 50"
  local given = string.rep("a", 64)
  assert(test_key.sealing_digest(database, said, said .. " " .. given) == given)
  assert(test_key.sealing_digest(database, said) == own)
  -- Another file, by what `fstat` said of it, or a seed of the same file that is no digest, is not taken.
  assert(test_key.sealing_digest(database, said, "10 20 30 40 51 " .. given) == own)
  assert(test_key.sealing_digest(database, said, "10 20 30 40 5 " .. given) == own)
  assert(test_key.sealing_digest(database, said, said .. " " .. string.rep("g", 64)) == own)
  assert(test_key.sealing_digest(database, said, said .. " " .. given .. "0") == own)
  assert(test_key.sealing_digest(database, said, said) == own)
  assert(test_key.sealing_digest(database, said, said .. " " .. string.rep("A", 64)) == own)
  -- A file nothing was said of takes no seed.
  assert(test_key.sealing_digest(database, "", " " .. given) == own)
end
