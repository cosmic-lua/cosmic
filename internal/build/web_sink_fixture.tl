--- A sink that keeps what an app logs, for the tests of [`cosmic.web`]. Test support.

local type Web = require("cosmic.web")

local record web_sink_fixture
  --- A sink and what it was given.
  record Recording
    sink: Web.Sink
    --- Each line, in order.
    lines: {string}
  end
end

--- Returns a sink that keeps its lines.
function web_sink_fixture.recording(): web_sink_fixture.Recording
  local lines: mut {string} = {}
  local sink: Web.Sink = { line = function(_self: Web.Sink, text: string)
    lines[#lines + 1] = text
  end }
  return { sink = sink, lines = lines }
end

return web_sink_fixture
