--- A limit in seconds on a command line: the rule `--timeout` and `--deadline` are read by, and the form messages
--- show it in.

local record seconds
end

local SECOND_NS <const> = 1000000000

--- Returns the limit that `text` gives, in nanoseconds: a decimal number of seconds such as `30` or `0.2`, above 0
--- and at most `most`. Returns nil and what the option must be (`must be ...`) for any other text.
function seconds.read(text: string, most: integer): integer?, string
  local value = tonumber(text)
  local shown = if text == "" then "\"\"" else text end
  if value == nil or text:match("^%d+%.?%d*$") == nil then
    return nil, "must be a number of seconds, such as 30 or 0.2, not " .. shown
  end
  if value > most then return nil, ("must be at most %d seconds, not %s"):format(most, shown) end
  -- `most` seconds fit in an integer's nanoseconds, so this does too.
  local ns = math.tointeger(value * SECOND_NS) or math.floor(value * SECOND_NS + 0.5)
  if ns < 1 then return nil, "must be above 0, not " .. shown end
  return ns, ""
end

--- Returns `ns` nanoseconds in seconds with their unit, as a message shows a limit: `30 s`, `0.2 s`.
function seconds.shown(ns: integer): string
  return ("%.15g s"):format(ns / SECOND_NS)
end

return seconds
