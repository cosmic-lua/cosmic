-- The chunks of an HTTP/1.1 body (RFC 9112 7.1) that need no judgement, joined, as the core provides it for
-- [`cosmic.http.wire`].
--- @kind binding

local record chunks
  -- The data of the plain chunks of `text` from `at`, joined, as many as hold no more than `most` bytes, and where the
  -- text goes on after them; nil alone where there is none. A plain chunk is 1 to 7 hex digits, the first not 0, CRLF, its
  -- data, CRLF, all in `text`: any other, valid or not, is left, and all after it.
  join: function(text: string, at: integer, most: integer): string?, integer
end

return chunks
