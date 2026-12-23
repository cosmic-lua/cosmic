--- The delimiter that an option of [`cosmic.csv`] or [`cosmic.csv.file`] names, checked in one place.
--- @computes

local record CsvDelimiter
end

--- The delimiter an option names, `,` for nil. Raises, naming the caller of
--- the function that calls this, when it is not one byte or is a quote or a
--- line break.
function CsvDelimiter.of(named: string?): string
  if named == nil then
    return ","
  end
  if #named ~= 1 then
    error("csv: the delimiter is one byte, not a string of length " .. tostring(#named), 3)
  end
  if named == '"' or named == "\r" or named == "\n" then
    error("csv: the delimiter cannot be a quote or a line break", 3)
  end
  return named
end

return CsvDelimiter
