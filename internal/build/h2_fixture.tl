--- HTTP/2 frames for the fuzz properties of [`cosmic.http.h2`]. Test support.

local H2 = require("cosmic.http.h2")

local record h2_fixture
end

--- Returns a frame of `kind` on `stream`, as sent on the wire.
function h2_fixture.frame(kind: integer, flags: integer, stream: integer, payload: string): string
  return H2.frame({ type = kind, flags = flags, stream = stream, payload = payload })
end

return h2_fixture
