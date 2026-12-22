--- Proves that a list of digests trusts the set it names, however it is written, and that its PEM is made once.

local Codec = require("cosmic.codec")
local Test = require("cosmic.test")
local Trust = require("internal.cosmic.trust")

--- The carried roots are read from the binary's own database.
Test.policy{ grants = { { path = "o/cosmic.db", letters = "r" } } }

--- The PEM of what `roots` and `ca` choose.
local function pem_of(roots: {string}, ca?: string): string
  return (assert(Trust.pem(assert(Trust.chosen(roots, ca, "test", 1)), "test")))
end

--- How many certificates `pem` holds.
local function certificates(pem: string): integer
  local _, count = pem:gsub("%-%-%-%-%-BEGIN CERTIFICATE", "")
  return count
end

local function test_a_list_trusts_the_set_it_names_however_it_is_written()
  local all = Trust.minimal_roots()
  local one, two, three = assert(all[1]), assert(all[2]), assert(all[3])
  local pem = pem_of({ one, two })
  local extra = certificates(pem) - 2 -- what $SSL_CERT_FILE names, if set
  assert(extra >= 0 and pem_of({ one, two }) == pem)
  for name, same in pairs({
      reordered = { two, one }, repeated = { one, two, one }, upper = { one:upper(), two },
      colons = { (one:gsub("..", "%0:", 31)), two } }) do
    assert(pem_of(same) == pem, name)
  end
  for name, other in pairs({ fewer = { one }, another = { one, three }, more = { one, two, three } }) do
    local other_pem = pem_of(other)
    assert(other_pem ~= pem and certificates(other_pem) == extra + #other, name)
  end
  assert(pem_of(all) == assert(Trust.pem(assert(Trust.chosen("minimal", nil, "test", 1)), "test")))
end

local function test_a_ca_is_trusted_beside_the_list_and_not_kept_with_it()
  local all = Trust.minimal_roots()
  local one, two = assert(all[1]), assert(all[2])
  local alone, ca = pem_of({ one }), pem_of({ two })
  assert(certificates(pem_of({ one }, ca)) == certificates(alone) + certificates(ca))
  assert(pem_of({ one }) == alone)
end

--- A list that was read once does not let another, whose digests join to the same text, past the check of each.
local function test_a_list_whose_digests_join_to_a_known_text_is_refused()
  local all = Trust.minimal_roots()
  local one, two = assert(all[1]), assert(all[2])
  local _ = pem_of({ one, two })
  Test.raises(function() local _ = pem_of({ one .. "\n" .. two }) end, "opts.roots[1] must be a root's SHA-256")
  Test.raises(function() local _ = pem_of({ one, "abc" }) end, "opts.roots[2] must be a root's SHA-256")
end

--- More lists than are kept are each trusted as they read.
local function test_many_lists_are_each_trusted_as_they_read()
  local one = assert(Trust.minimal_roots()[1])
  local pem = pem_of({ one })
  for i = 1, 70 do
    local unknown = Codec.hex(string.pack(">I4", i) .. ("\0"):rep(28))
    assert(pem_of({ one, unknown }) == pem, i)
  end
  assert(pem_of({ one }) == pem)
end

local function test_the_pem_of_a_list_is_made_once()
  local roots = Trust.minimal_roots()
  local pem = pem_of(roots)
  collectgarbage("collect")
  collectgarbage("stop")
  local before = collectgarbage("count")
  local again = pem_of(roots)
  local grew = (collectgarbage("count") - before) * 1024
  collectgarbage("restart")
  assert(again == pem and grew < #pem // 4, ("%d bytes for a PEM of %d"):format(math.floor(grew), #pem))
end
