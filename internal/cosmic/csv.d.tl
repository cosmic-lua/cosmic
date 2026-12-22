-- CSV text cut into records by the core's scanner, as [`cosmic.csv`] reads it. A delimiter is one byte; which bytes
-- may be one is the caller's to check.
--- @kind binding

local record csv
  -- At most `most` records of `text` (every one where nil), each a list of its fields, blank lines left out, and the
  -- line each began on. For text that is not CSV: nil, why, and the line and column of the fault.
  records: function(text: string, delimiter: string, most?: integer): (mut {{string}}, mut {integer}) |
    (nil, string, integer, integer)
  -- Each record of `text` after its first as a table from `keys`, distinct names, one for each field of the first
  -- record, to its field, and the line each began on. Refuses as `records` does, and refuses a record whose width is not
  -- the first's. A blank line is left out but for one before a later record under one key, a row of one empty field.
  rows: function(text: string, delimiter: string, keys: {string}): (mut {{string:string}}, mut {integer}) |
    (nil, string, integer, integer)
  -- `records` as text, each ended by `line_end`, a field in quotes where [`encode_field`] puts it in them and where it is
  -- the empty only field of its record. Nil and why for a record with no fields and for a field that is no string.
  encode: function(records: {{string}}, delimiter: string, line_end: string): (string) | (nil, string)
  -- `field` as text, in quotes with each quote doubled where a reader would take it for something else: it holds the
  -- delimiter, a quote, CR or LF, begins with the UTF-8 byte order mark, or is empty where `quote_empty`.
  encode_field: function(field: string, delimiter: string, quote_empty: boolean): string
end

return csv
