--- Worked examples for [`cosmic.url`], shown by `cosmic docs` and run by
--- `cosmic test`.

local Url = require("cosmic.url")

local record Example
end

--- Escape a file name or search term one piece at a time before putting it in a URL. Its space, `&` and `/` stay data
--- instead of ending the segment or the query value.
function Example.escape()
  local name = "Q3 report/final.pdf"
  local url = "https://example.com/files/" .. Url.escape(name) .. "?q=" .. Url.escape("a&b c")
  print(url) -- https://example.com/files/Q3%20report%2Ffinal.pdf?q=a%26b%20c
  assert(url == "https://example.com/files/Q3%20report%2Ffinal.pdf?q=a%26b%20c", url)
end

--- Unescaping accepts hex digits in either case. A `%` without two hex digits returns a failure naming its byte.
function Example.unescape()
  assert(assert(Url.unescape("caf%C3%a9")) == "caf\xc3\xa9")
  local text, why = Url.unescape("100%")
  print(why) -- url: '%' at byte 4 is not followed by two hex digits
  assert(text == nil and tostring(why) == "url: '%' at byte 4 is not followed by two hex digits", why)
end

--- Maps a request path to a file under a root directory by its segments. Empty segments and `.` drop out. Any segment
--- that would climb out of the root, escaped or not, is refused.
function Example.segments()
  local segs = assert(Url.segments("/docs//a%20b/./index.html"))
  assert(table.concat(segs, "|") == "docs|a b|index.html")
  print("/srv/www/" .. table.concat(segs, "/")) -- /srv/www/docs/a b/index.html
  local none, why = Url.segments("/docs/%2e%2E/etc/passwd")
  assert(none == nil, "a climb was let through")
  print(why) -- url: the segment at byte 7 is '..', which climbs out of the path
end

--- An absolute URL's parts: the scheme and host lowercased, an IPv6
--- host out of its brackets, the rest as written.
function Example.parse()
  local parts = assert(Url.parse("HTTPS://user@[::1]:8443/a%2Fb?x=1#top"))
  assert(parts.scheme == "https" and parts.userinfo == "user" and parts.host == "::1")
  assert(parts.port == 8443 and parts.path == "/a%2Fb" and parts.query == "x=1" and parts.fragment == "top")
  local bad, why = Url.parse("https://example.com/a file")
  assert(bad == nil)
  print(why) -- url: the URL holds a space at byte 22; escape a path segment or query value with Url.escape
end

--- Reads a search form's fields from a query string. `+` becomes a space, and a name sent twice keeps both values in
--- order. A bad escape returns a failure so the caller can respond with 400.
function Example.query()
  local q = assert(Url.decode_query("q=hello+world&tag=a&tag=b%2Bc&page=2"))
  assert(Url.query_first(q, "q") == "hello world")
  assert(table.concat(Url.query_all(q, "tag"), ",") == "a,b+c")
  assert(Url.query_last(q, "page") == "2")
  local text = Url.encode_query({ { name = "q", value = "a&b c" }, { name = "page", value = "2" } })
  print(text) -- q=a%26b+c&page=2
  assert(text == "q=a%26b+c&page=2", text)
  local bad, why = Url.decode_query("q=100%")
  assert(bad == nil)
  print(why) -- url: '%' at byte 6 is not followed by two hex digits
end

--- `resolve` follows a reference from a base, like a link on a page. A base that is only a path resolves paths.
function Example.resolve()
  print(Url.resolve("https://example.com/docs/guide/intro.html", "../api/index.html"))
  -- https://example.com/docs/api/index.html
  assert(Url.resolve("/xl/worksheets/sheet1.xml", "../sharedStrings.xml") == "/xl/sharedStrings.xml")
end

return Example
