-- The Huffman code of HTTP/2 header text (RFC 7541 5.2), as the core provides it for [`cosmic.http.hpack`].
--- @kind binding

local record hpack
  -- How many bytes `encode` makes of `text`.
  encoded_length: function(text: string): integer
  -- `text` in the code, padded to a byte with the start of EOS.
  encode: function(text: string): string
  -- The text whose code is `data`; or nil and why: `data` holds EOS, or its padding is longer than 7 bits or is not
  -- the start of EOS.
  decode: function(data: string): string?, string
end

return hpack
