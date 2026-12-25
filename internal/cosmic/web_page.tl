--- Whether this program runs in a web page, apart from the page's streams ([`internal.cosmic.page_stream`]), which bring TLS: a
--- program that only starts children asks this too.

local sys = require("cosmic.sys")

local record WebPage
end

local running, _ = sys.uname()
local here <const> = running ~= nil and running.sysname == "wasi"

--- Whether this program runs in a page.
function WebPage.here(): boolean
  return here
end

return WebPage
