--- `cosmic json [options] [path] [file|-]` settles a quick question about a JSON file without a script, such as
--- whether a key `x` exists or what is under `users[0]`. It reads the file, or standard input when the file is `-` or
--- absent. It prints the value at the path. By default it lays the value out for reading, as FracturedJson does
--- ([`Json.TextLayout`]'s `"fractured"`): short values stay on one line and similar rows align in columns. Use
--- `--compact` for a single line. With `-r`, a string prints as its text.
---
--- Paths:
---
--- A path is a JSONPath query (RFC 9535), in the subset that [`Json.query`] reads. Put it in single quotes, because a
--- shell expands `$` and `[0]`: `cosmic json '$.users[0].name' export.json`.
---
--- - `$` is the document, and comes first.
--- - `.key` is a key that is a word. `["a key"]` (a JSON string) or `['a key']` is any key.
--- - `[0]` is an index counted from 0, and `[-1]` counts from the end.
--- - A key that holds `'` is written `["it's"]`. Inside a shell's single quotes, its `'` is `'\''`:
---   `cosmic json '$["it'\''s"]'`.
--- - `*` (`.*` or `[*]`) is every member of an object or every element of an array. `..key`, `..[n]` and `..*` match
---   that selector at any depth, the current level too (`$..id`, `$.users[*].name`).
--- - Filters, slices and unions are refused by name: this is a lookup, not a query language. To count or sum, use
---   `cosmic sql`.
---
--- A query that can match many values prints each match as a
--- `path = value` line, with the value as compact JSON
--- (`$.users[0].name = "ann"`). The order is the one RFC 9535 gives
--- (arrays by index, keys in byte order), and a value reached twice
--- prints once. With `-r`, it prints only the raw values, one to a line;
--- a string prints as its text, so a string with a newline spans lines.
--- Without `-r`, or with `--flat`, every line is one JSON value.
---
--- With one word, the word is the path when it begins with `$`, and the
--- file otherwise. Give a file named `$x.json` as `./$x.json`. After `--`,
--- the words are `[path] file`, whatever they begin with.
---
--- The value is printed as [`Json.encode`] writes it, not copied byte for
--- byte: `1e2` prints as `100.0`, and a big integer loses precision.
---
--- Other outputs:
---
--- - `--exists` prints nothing, and tells only by its exit status: 0
---   when the path is found, or when at least one value of a many-value
---   query matches.
--- - `--keys` lists an object's keys, sorted, one per line, or prints an
---   array's length.
--- - `--type` prints a summary of the value's type
---   (`{ids: [2 x number], ok: boolean}`).
--- - `--keys` and `--type` do not take a query with `*` or `..`, which
---   can match many values.
--- - `--flat` prints every leaf under the path (the whole document when
---   there is no path) as `path = value` lines, and an empty object or
---   array as `{}` or `[]`. Each path is in a shorthand form that this
---   command reads back (`$.users[1].email`, `$["a key"][0]`). So
---   `cosmic json --flat export.json | grep -i email` finds a leaf, and
---   you can paste its path into `cosmic json '$.users[1].email' export.json`.
---
--- JSON Lines:
---
--- With `--lines`, the input is JSON Lines (NDJSON): one JSON value per line, as [`Json.decode_lines`] reads it, with
--- blank lines skipped. `cosmic json` looks up the path in each line and prints matches in line order. A single-value
--- path prints as compact JSON, one per line (or as its text for a string with `-r`). A many-value query prints each
--- match in the same format it uses for a single document.
---
--- A line without the path prints nothing (unlike jq, which prints `null`). A `null` value at the path prints as
--- `null`. If a line is not valid JSON, matches found before it still print before the error. For example,
--- `cosmic json --lines -r '$.user.screen_name' tweets.ndjson` prints each tweet's user name.
---
--- `--lines` works with `--exists` (exit 0 when any line holds the path) and no other mode. It exits 0 when at least
--- one line matches, and 1 when none does, printing `<query>: no match in any line`. It exits 5 when a line is not
--- JSON, naming that line.
---
--- Without `--exists` or `--lines`, a missing path writes its JSON Pointer to standard error up to the first missing
--- segment (`no value at pointer "/users/4"`). A many-value query that matches nothing writes `<query>: no match` to
--- standard error. A `null` value counts as found.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "look up a path in a JSON file",
  usage = "[options] [--] [path] [file|-]",
  examples = {
    { line = "'$.users[0].name' export.json", about = "print one value" },
    { line = "--flat export.json", about = "print every value with its path" },
    { line = "--keys export.json", about = "list the top-level keys" },
    { line = "--lines -r '$.user.name' events.ndjson", about = "print one field of each line" },
  },
  spec = {
    ["--compact"] = { about = "print the value on one line" },
    ["--raw"] = { about = "print a string without quotes, or a query's matches as bare values",
      aliases = { "-r" } },
    ["--flat"] = { about = "print every leaf under the path as a `path = value` line" },
    ["--exists"] = { about = "print nothing; exit 0 when the path exists, 1 when not" },
    ["--lines"] = { about = "read JSON Lines, look up the path in each line, and print each result" },
    ["--keys"] = { about = "list an object's keys, sorted, or an array's length" },
    ["--type"] = { about = "print a summary of the value's type, not the value" },
    ["--shape"] = { moved = "--type prints the value's type" },
  },
}

return command
