--- Text a peer sent, quoted for a failure's message.

local record quoted
end

--- `text` in double quotes on one line, cut to 400 bytes and "..."
--- where it is longer: a failure goes to logs and terminals, so no byte
--- of it ends the line or starts a terminal's control sequence. Each control
--- character is an escape, and so are U+0080 to U+009F, the line
--- separators and the marks that turn the direction of the text around
--- them, and every byte past ASCII where `text` is not UTF-8.
function quoted.line(text: string): string
  local cut = text
  if #text > 400 then
    local last = 400
    -- A character the cut would split goes whole.
    while last > 397 and ((text:byte(last + 1) or 0) & 0xc0) == 0x80 do last = last - 1 end
    cut = text:sub(1, last) .. "..."
  end
  local out = ("%q"):format(cut):gsub("\\\n", "\\n")
  local function escaped(bytes: string): string
    return (bytes:gsub(".", function(byte: string): string
      return ("\\%03d"):format(byte:byte() or 0)
    end))
  end
  if utf8.len(out) == nil then return (out:gsub("[\127-\255]+", escaped)) end
  return (out:gsub("\127", escaped):gsub("\216\156", escaped):gsub("\194[\128-\159]", escaped):gsub("\226\128[\142\143\168-\174]", escaped)
    :gsub("\226\129[\166-\169]", escaped))
end

return quoted
