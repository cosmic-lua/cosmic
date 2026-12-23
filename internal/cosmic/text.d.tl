-- Text cut into lines, lists sorted by their bytes, hex, base64 and URL percent-escapes coded, as the core
-- provides them for [`cosmic.shell`] and [`cosmic.codec`].
--- @kind binding

local record text
  -- A new list of the lines of `text`, each without its newline: a last line with no
  -- newline is one too, and none follows a last newline. Where `bare`, a
  -- `\r` at the end of a line goes too.
  lines: function(text: string, bare: boolean): mut {string}
  -- How many newlines bytes `i` through `j` of `text` hold (from 1, as
  -- string.sub counts, clamped to the text), and where the last of them
  -- is, or 0 where none is.
  newlines: function(text: string, i: integer, j: integer): integer, integer
  -- The integer keys of `set`, ascending, comma-separated, each run of
  -- adjacent ones as its first, a `+` and how many follow it (`5+3` is 5
  -- to 8), and one alone as itself; "" for an empty set.
  runs: function(set: {integer:boolean}): string
  -- The largest line of `text`, a list of lines from 0 up as [`runs`] writes
  -- a set of them, and how many lines it names. Nil where `text` is empty or
  -- no such list, or names more than `most` lines.
  runs_end: function(text: string, most: integer): integer?, integer?
  -- Puts each line of `text`, a list [`runs_end`] took, in `set`. Where
  -- `places` is given, a line past `base` is not itself put there but the one
  -- `places` holds at the line less `base`. The first line `places` holds none
  -- for, which are left out, or nil. An error where `text` is no such list.
  add_runs: function(set: mut {integer:boolean}, text: string, base?: integer, places?: {integer}): integer?
  -- `text` with each line that holds a tab and ends with a newline
  -- rewritten after its first tab: each integer that opens a run there
  -- (digits, then optionally a `+` and any digits) spelled as its
  -- distance from where the run before it ended (0 before the first), the
  -- rest kept. A run ends at its first plus the digits after its `+`.
  -- Digits past the largest integer read as 0, and distances wrap as
  -- [`Number.wrapping_sub`] does. Every other line is kept as it is.
  packed: function(text: string): string
  -- A new list of the strings of `list`, sorted by their bytes as
  -- `LC_ALL=C sort` orders them.
  sort: function(list: {string}): mut {string}
  -- `bytes` as base64 text: the URL-safe alphabet where `url`, else the
  -- standard one, with `=` padding to a multiple of four characters where
  -- `padded`. No line breaks.
  base64: function(bytes: string, url: boolean, padded: boolean): string
  -- Whether `text` is an HTTP token (RFC 9110 5.6.2): one byte or more,
  -- each a letter, a digit or one of ``!#$%&'*+-.^_`|~``.
  http_token: function(text: string): boolean
  -- Whether `text` holds a byte no HTTP header value holds: a control
  -- byte other than a tab, or DEL.
  http_controls: function(text: string): boolean
  -- Reads the header lines of `chunk` from `at` (from 1) into `headers`,
  -- by lowercased name, while each is one an HTTP/1 head's parser takes
  -- as it is: a whole line ending in CRLF within its budget (`line_bytes`,
  -- or what is left of `head_left` where that is less), with no other
  -- CR, not folded, a token, a `:`, and a value, trimmed of spaces and
  -- tabs at either end, that [`http_controls`] finds nothing in, of a
  -- name not in `headers` yet; at most `count_left` lines. Stops before
  -- any other line, the blank one that ends the head among them. Returns
  -- where it stopped, how many lines it took, and their bytes.
  http_fields: function(chunk: string, at: integer, line_bytes: integer, head_left: integer, count_left: integer,
    headers: mut {string:string}): integer, integer, integer
  -- The lines of a reply's `headers` (a name to a value or a list of
  -- them) as `Name: value\r\n` text in name order, one for each value of
  -- a list, Content-Length left out; the Content-Length's value, or
  -- false for none; and its name as given ("" for none). Where a reply
  -- may not send them: nil, what is wrong and the name it is wrong of,
  -- tried in this order and within each by names in byte order --
  -- "unsendable" (a name that is no token, a value holding a byte
  -- [`http_controls`] finds), "owned" (Date, Transfer-Encoding,
  -- Connection, in any case), "twice" (Content-Length under more than
  -- one name; all of them, joined by " and "), "list" (a Content-Length
  -- list). Raises for a value of a token's name that is not a string or
  -- a list of strings.
  http_field_lines: function(headers: {string: string | {string}}): (string, string | false, string) | (nil, string, string)
  -- `bytes` as lowercase hexadecimal, two digits per byte.
  hex: function(bytes: string): string
  -- `data` with each byte XORed with the byte of the four-byte `key` at
  -- its place modulo 4, as a WebSocket frame's payload is masked and
  -- unmasked. A key of any other length raises.
  mask: function(data: string, key: string): string
  -- Bytes `firsts[i]` to `lasts[i]` of `strings[i]` for each `i` from
  -- `from` to `to`, joined: what `table.concat` of their `sub`s gives,
  -- with the one copy. Raises where a table has no string or integer at
  -- such an `i`, or a range is outside its string.
  slices: function(strings: {integer: string}, firsts: {integer: integer}, lasts: {integer: integer},
    from: integer, to: integer): string
  -- The bytes hexadecimal `text` spells, reading either case. Else nil and
  -- the 1-based place of the first byte that is not a hex digit, or 0
  -- where `text` has an odd length.
  unhex: function(text: string): string?, integer
  -- `text` with every byte but the unreserved ones (A-Z a-z 0-9 `-` `.`
  -- `_` `~`) written as `%` and two uppercase hex digits.
  url_escape: function(text: string): string
  -- The bytes percent-escaped `text` spells, each `%` and two hex digits
  -- of either case read as the byte they name. A `%` not followed by two
  -- hex digits stays where `lenient`; else the answer is nil and the
  -- 1-based place of the first such `%`.
  url_unescape: function(text: string, lenient: boolean): string?, integer
  -- What the records of a pax header's `body` say of `path`, `linkpath`,
  -- `size`, `mtime`, `uid` and `gid`, by key, the last record of a key
  -- standing; and "" at `GNU.sparse.` where a key starts so. A record with
  -- a length it cannot have ends the records.
  pax_fields: function(body: string): {string: string}
  -- The first pair of the query or form `text` at or after byte `at`, empty
  -- pieces passed over: where to go on for the next, its name and its
  -- value, a `+` in each read as a space and then its escapes as
  -- [`url_unescape`] reads them. Nil and 0 where no pair is left; nil and
  -- the 1-based place of a `%` it refuses.
  query_pair: function(text: string, at: integer, lenient: boolean): (integer, string, string) | (nil, integer)
  -- Where the parts of the absolute URL `text` meet, each from 1: the
  -- first space or control byte (0 for none); the last byte of its scheme
  -- (0, and nothing after it, where `text` does not start with a scheme
  -- and `://`); the last byte of its authority; the byte after the
  -- authority's first `@` (0 for none); the last byte of the run of
  -- RFC 3986 reg-name bytes, escapes left out, that its host and port
  -- start with; the last byte of its path; and its `#`, or one past its
  -- end.
  url_marks: function(text: string): integer, integer, integer, integer, integer, integer, integer
  -- Why [`unbase64`] refused a text: a length not a multiple of 4, one
  -- character over (unpadded), `=` out of place, a byte outside the
  -- alphabet, or nonzero bits in the last character.
  enum Refusal
    "length"
    "over"
    "padding"
    "byte"
    "bits"
  end
  -- The bytes `text` spells in base64: the URL-safe alphabet where `url`,
  -- else the standard one. `padded` says `text` must carry `=` padding to a
  -- multiple of four characters, or must carry none; where `lines`, every
  -- `\r` and `\n` is skipped first. Else nil, the 1-based place in `text`
  -- the refusal names (for `length`, `over` and `bits`, the length without
  -- line breaks) and why.
  unbase64: function(text: string, url: boolean, padded: boolean, lines: boolean): string?, integer, Refusal
end

return text
