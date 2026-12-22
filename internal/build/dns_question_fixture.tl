--- What a DNS query asks, read from its bytes by hand, for a test that
--- stands in for a name server: nothing of [`cosmic.dns`], so a query
--- that codec would misread is not misread here alike.

local record dns_question_fixture
  --- What a DNS query asks, as [`dns_question_fixture.question`] reads it.
  record Asked
    --- The name, its labels joined by dots.
    name: string
    qtype: integer
    --- Where the question ends in the query: the byte before the next section.
    after: integer
  end
end

--- The question of a DNS `query`: its name, its type and where it ends.
--- @param query the bytes of a query of one question
--- @return what it asks
function dns_question_fixture.question(query: string): dns_question_fixture.Asked
  local labels: mut {string} = {}
  local at = 13
  while true do
    local size = query:byte(at)
    assert(size ~= nil, "a malformed query")
    if size == 0 then break end
    labels[#labels + 1] = query:sub(at + 1, at + size)
    at = at + size + 1
  end
  local qtype = string.unpack(">I2", query, at + 1)
  return { name = table.concat(labels, "."), qtype = qtype, after = at + 4 }
end

return dns_question_fixture
