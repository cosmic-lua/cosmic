--- A reader that fails, for the tests of the archive formats. Test support.

local Stream = require("cosmic.stream")
local type Failure = require("cosmic.failure")

local record failing_reader_fixture
end

--- What [`failing_reader_fixture.after`] returns.
local class FailingAfter is Stream.Reader
  mut data: string
  failure: Failure

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    local data = self.data
    if data == "" then return nil, self.failure end
    self.data = ""
    return data
  end

  function close(self): (true) | (nil, Failure) return true end
end

--- Returns a reader that yields `data` in one read, then fails with `failure`.
function failing_reader_fixture.after(data: string, failure: Failure): Stream.Reader
  local r: FailingAfter = { data = data, failure = failure, skip = nil }
  return r
end

return failing_reader_fixture
