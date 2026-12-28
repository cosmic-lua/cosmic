--- HTTP/1.1 replies as a server writes them, for a test whose server is a socket. Test support.

local record http_reply_fixture
end

--- Returns a whole reply with a status line, `head`'s header lines, and `body`, closing the connection after it.
function http_reply_fixture.whole(status: string, head: string, body?: string): string
  body = body or ""
  return "HTTP/1.1 " .. status .. "\r\n" .. head ..
    "Content-Length: " .. tostring(#body) .. "\r\nConnection: close\r\n\r\n" .. body
end

--- Returns a whole reply whose body has media type `kind`, closing the connection after it.
function http_reply_fixture.typed(status: string, kind: string, body: string): string
  return "HTTP/1.1 " .. status .. "\r\nContent-Type: " .. kind .. "\r\nContent-Length: " ..
    tostring(#body) .. "\r\nConnection: close\r\n\r\n" .. body
end

--- Returns a whole reply numbered `n` with a status line, `head`'s header lines, and `body`, closing the connection
--- after it.
function http_reply_fixture.numbered(n: integer, status: string, head: string, body?: string): string
  body = body or ""
  return "HTTP/1.1 " .. status .. "\r\nX-N: " .. tostring(n) .. "\r\n" .. head ..
    "Content-Length: " .. tostring(#body) .. "\r\nConnection: close\r\n\r\n" .. body
end

return http_reply_fixture
