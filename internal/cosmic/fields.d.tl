-- The header lines of an HTTP/1.1 head (RFC 9112 5) that need no judgement, as the core provides them for
-- [`cosmic.http.wire`].
--- @kind binding

local record fields
  -- Reads the header lines of `chunk` from `at` (from 1) into `headers`, by lowercased name, while each is a plain one
  -- within its budget (`line_bytes`, or what is left of `head_left` where that is less), of a name not in `headers` yet;
  -- at most `count_left` lines. A plain line is a token of at most 256 bytes, a `:`, a value, trimmed of spaces and tabs
  -- at either end, with no control byte but a tab in it, and CRLF, all in `chunk`. Stops before any other line, valid or
  -- not, the blank one that ends the head among them. Returns where it stopped, how many lines it took, and their bytes.
  read: function(chunk: string, at: integer, line_bytes: integer, head_left: integer, count_left: integer,
    headers: mut {string:string}): integer, integer, integer
end

return fields
