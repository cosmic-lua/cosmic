--- The command line of a verb that serves a proxy: where it listens, and
--- the files it reads its secrets from.

local Fs = require("cosmic.fs")
local Ip = require("internal.cosmic.ip")
local Net = require("cosmic.net")

local record ProxyLine
  --- Where a proxy listens.
  record At
    address: Net.Address
    --- `address` as `host:port`, an IPv6 host in brackets.
    shown: string
  end
end

--- The most a secret's file holds.
local SECRET_MOST <const> = 1 << 20

--- Where `text`, the value of `--listen`, says to listen, or nil and why it is refused.
function ProxyLine.listen(text: string): ProxyLine.At?, string
  local bytes, port = Ip.endpoint(text)
  if bytes == nil or port == 0 then
    return nil, "--listen takes a numeric host:port, such as 127.0.0.1:1080 or [::1]:1080"
  end
  return { address = Net.tcp(Ip.text(bytes), port), shown = Ip.endpoint_text(bytes, port) }, ""
end

--- Reads `path` whole, refused where its group or others may read it.
function ProxyLine.secret(path: string): string?, string
  local st, trouble = Fs.stat(path)
  if st == nil then return nil, tostring(trouble) end
  if (st.mode & 0x3f) ~= 0 then
    return nil, path .. ": its group or others may read it (chmod 600 it)"
  end
  local text, why = Fs.read(path, SECRET_MOST)
  if text == nil then return nil, tostring(why) end
  return text, ""
end

--- The password in the file at `path`, its first line, as `read` reads it; nil and why where it holds none.
function ProxyLine.password(read: function(path: string): (string?, string), path: string): string?, string
  local text, why = read(path)
  if text == nil then return nil, why end
  local first = text:match("^[^\n]*")!:gsub("\r$", "")
  if #first == 0 or #first > 255 then
    return nil, path .. ": its first line is the password, 1 to 255 bytes"
  end
  return first, ""
end

return ProxyLine
