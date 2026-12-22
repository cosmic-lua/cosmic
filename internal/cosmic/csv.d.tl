-- CSV text cut into records by the core's scanner, as [`cosmic.csv`] reads it. A delimiter is one byte; which bytes
-- may be one is the caller's to check.
--- @kind binding

local record csv
  -- What is wrong with a text: a quote never closed, one inside an unquoted field, a byte after a closing quote that is
  -- neither the delimiter nor a line end, or a record of another width than the header's.
  enum Fault
    "unclosed"
    "stray"
    "after"
    "width"
  end

  -- At most `most` records of `text` (every one where nil), each a list of its fields, blank lines left out, and the
  -- line each began on. For text that is not CSV: nil, the fault, its line and column, and 0.
  records: function(text: string, delimiter: string, most?: integer): (mut {{string}}, mut {integer}) |
    (nil, csv.Fault, integer, integer, integer)
  -- Each record of `text` after its first as a table from `keys`, distinct names, one for each field of the first
  -- record, to its field, and the line each began on. Refuses as `records` does, and refuses a record of another width
  -- than the first's, with its number of fields last. A blank line is left out but for one before a later record under
  -- one key, a row of one empty field.
  rows: function(text: string, delimiter: string, keys: {string}): (mut {{string:string}}, mut {integer}) |
    (nil, csv.Fault, integer, integer, integer)
  -- `records` as text, each ended by `line_end`, a field in quotes where [`encode_field`] puts it in them and where it is
  -- the empty only field of its record. The lists are read raw. Nil and why for a
  -- record that is no list or has no fields and for a field that is no string.
  encode: function(records: {{string}}, delimiter: string, line_end: string): (string) | (nil, string)
  -- `field` as text, in quotes with each quote doubled where a reader would take it for something else: it holds the
  -- delimiter, a quote, CR or LF, begins with the UTF-8 byte order mark, or is empty where `quote_empty`.
  encode_field: function(field: string, delimiter: string, quote_empty: boolean): string
end

return csv
