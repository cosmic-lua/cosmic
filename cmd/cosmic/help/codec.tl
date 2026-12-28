--- `cosmic codec <hex|base64|base64url> [-d] [--wrap N] [--lenient] [-o file] [file|-]` converts bytes to text and
--- back, for a token or a checksum, with no script to write. It reads the file, or standard input when the file is
--- `-` or omitted. By default it writes the encoding on one line with a newline. With `-d`, it writes the decoded
--- bytes and no newline. `-o <file>` writes to the file instead of standard output. If the input is refused, the file
--- stays unchanged.
---
--- The encodings are those of [`cosmic.codec`] and no others. `-d` is the only decode flag, because `base64 -d` and
--- `-D` differ across platforms. Encoding does not wrap unless `--wrap N` sets the column width, unlike GNU base64,
--- which wraps at 76.
---
--- Decoding ignores ASCII whitespace and is otherwise strict. An invalid character, misplaced padding, a bad length
--- or nonzero trailing bits exits 5 and reports the byte offset (from 0) in the input as given. base64 requires `=`
--- padding and base64url forbids it, matching how each is written. `--lenient` accepts the other form (missing
--- padding on base64, `=` padding on base64url) and is refused for hex. It reads the whole input at once.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "encode or decode base64, hex and the like",
  usage = "<hex|base64|base64url> [options] [file|-]",
  examples = {
    { line = "base64 notes.txt", about = "encode a file" },
    { line = "base64 -d notes.b64 -o notes.txt", about = "decode it into a file" },
  },
  spec = {
    ["--decode"] = { about = "decode text to bytes, ignoring whitespace", aliases = { "-d" } },
    ["-o"] = { value = "file", about = "write to the file, once the whole input is good", dash = "output" },
    ["--wrap"] = { value = "n", about = "wrap encoded text at n columns; no wrapping by default", integer = { min = 1 } },
    ["--lenient"] = { about = "with -d, accept missing base64 padding, or base64url padding" },
  },
}

return command
