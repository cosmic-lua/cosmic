--- `cosmic hash [options] [file|-]...` (or `cosmic hash check <sums>`): prints the digest of each file,
--- or of standard input for `-` or no file. The line is
--- `<hex>  <name>`, as `sha256sum` prints it, on every platform. Each
--- input, a file or standard input, is read a chunk at a time, so its
--- size does not change the memory used. `--json` prints an object a line,
--- `{path, algorithm, digest}`, for `cosmic json --lines`.
---
--- `-a` (`--algorithm`) names one of the algorithms [`cosmic.hash`] has:
--- `sha512` (the default), `sha384`, `sha256`, `sha224`, `sha3-224`,
--- `sha3-256`, `sha3-384`, `sha3-512` and `blake2s`, and `unsafe-sha1` and
--- `unsafe-md5`, broken ones, for a sums file that names them: their
--- collisions are practical, so a digest of either proves nothing about
--- bytes an attacker could choose.
---
--- Names are written as GNU writes them. A name with a backslash, a newline
--- or a carriage return starts its line with `\` and has `\\`, `\n` and `\r` in
--- it; all three read back. To hash a file named `-` or `check`, give it as
--- `./-` or `./check`. `check` is a command only as the first word:
--- `cosmic hash -a sha256 check SUMS` digests the files `check` and `SUMS`.
---
--- `cosmic hash check <sums>` (`-` for standard input) verifies a sums file in
--- that format: text and `*` binary markers, escaped names, and blank
--- and `#` lines skipped. The digest size follows `-a`; with no `-a`,
--- the algorithm is the SHA-2 one the first digest is as long as, so a
--- SHA256SUMS file needs none. Name a SHA-3, BLAKE2s or unsafe one. Each file
--- prints `name: OK`, `name: FAILED`, or `name: FAILED open or read`,
--- with its name escaped as above. `--quiet` prints only the failures.
---
--- - BSD lines (`SHA256 (file) = hex`) and one-space separators are
---   malformed. A malformed line makes the exit 5, even when every
---   entry is OK. (GNU only warns, without `--strict`.)
--- - A CRLF sums file leaves the CR in each name.
--- - Each listed path is opened as given. A path that is not a regular
---   file is `FAILED open or read`. A sums file you do not trust can
---   still make it read any regular file you can read.
---
--- `--hmac-file <path>` makes each digest an HMAC under the key in a file:
--- its bytes exactly, a trailing newline too, with a warning (write the
--- file with `printf %s`). `--hmac-file -` reads the key from standard
--- input when the input to hash is a file. No option takes the key itself:
--- it would show in `ps` and in the shell's history. Every algorithm has an HMAC, which also
--- streams. `--json` names it `hmac-sha256` and so on, and `check`
--- verifies HMACs when it is given a key.
---
--- `cosmic hash` prints no summary: its output is data. It exits 0 when
--- all is well, and 1 when a digest did not match. It exits 2, with
--- `cosmic: hash: ...` on standard error, for a command line it refuses, and 5
--- for a file to hash, a listed file, a sums file (a malformed line too) or a
--- write to standard output that it cannot use.
--- @public

local Flags = require("cosmic.flags")
local Hash = require("cosmic.hash")

--- `own` over the options both of `hash`'s commands take: the algorithm, and an HMAC's key.
local function shared(own: {string: boolean | Flags.Option}): {string: boolean | Flags.Option}
  local spec: mut {string: boolean | Flags.Option} = {
    ["--algorithm"] = { value = "name", aliases = { "-a" }, default = "sha512", about = "the digest's algorithm",
      choices = Hash.algorithms },
    ["--hmac"] = { moved = "--hmac-file <path> reads the key from a file, or from standard input for -" },
    ["--hmac-file"] = { value = "path", about = "make each digest an HMAC under the bytes of a file", dash = "input" },
  }
  -- The SHA-2 and SHA-3 algorithms' own options, before -a named them.
  for _, name in ipairs(Hash.algorithms) do
    if name:find("^sha") then
      spec["--" .. name] = { moved = "name the algorithm with -a " .. name }
    end
  end
  -- MD5 and SHA-1 are broken: their names say so.
  for _, name in ipairs({ "md5", "sha1" }) do
    spec["--" .. name] = { moved = "name the algorithm with -a unsafe-" .. name .. ", as it is broken" }
  end
  for name, option in pairs(own) do
    spec[name] = option
  end
  return spec
end

local command: Flags.Command = {
  about = "digest files, or check a sums file",
  usage = "[options] [file|-]... | check [options] <sums|->",
  examples = {
    { line = "notes.txt", about = "the SHA-512 of a file" },
    { line = "-a sha256 notes.txt", about = "another algorithm" },
    { line = "check SHA256SUMS", about = "verify a sums file" },
  },
  subcommands = {
    digest = {
      typed = "",
      -- A line that names no command runs this one, so its usage is the verb's.
      usage = "[options] [file|-]... | check [options] <sums|->",
      about = "print the digest of each file, or of standard input",
      spec = shared({
        ["--json"] = { about = "print a JSON object per input, one a line: {path, algorithm, digest}" },
        ["--check"] = { moved = "`cosmic hash check <sums>` checks a sums file" },
      }),
    },
    check = {
      usage = "[options] <sums|->",
      about = "verify the files a sums file lists, or one read from standard input for -",
      spec = shared({
        ["--quiet"] = { about = "print only the failures" },
        ["--algorithm"] = { value = "name", aliases = { "-a" }, choices = Hash.algorithms,
          about = "the digests' algorithm (default: the SHA-2 one the first digest is as long as)" },
      }),
    },
  },
}

return command
