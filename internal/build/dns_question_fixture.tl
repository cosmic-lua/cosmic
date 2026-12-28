--- Parses the question from raw DNS query bytes by hand, for tests that act as a name server. It does not use
--- [`cosmic.dns`], so a query that codec would misread is not misread the same way here.

local record dns_question_fixture
  --- The question parsed from a DNS query by [`dns_question_fixture.question`].
  record Asked
    --- The name, its labels joined by dots.
    name: string
    qtype: integer
    --- Where the question ends in the query: the byte before the next section.
    after: integer
  end
end

--- Returns the question from a DNS `query`: its name, its type, and where it ends.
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
