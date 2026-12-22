--- `cosmic rand <int|pick|shuffle|token|uuid> ...`: prints an id, a token,
--- a number or a shuffled list, with no script to write.
---
--- - `uuid [--v7] [-n N]` prints N UUIDs (default one, version 4).
---   Version 7 (RFC 9562) starts with the millisecond clock, then a 12-bit
---   counter, then entropy, so one run's values sort in the order they
---   were drawn. The counter is the RFC's method 3 (section 6.2): the
---   clock's fraction of the millisecond, increased by one where a draw
---   would not sort after the last. A clock that steps far back leaves
---   the values ahead of real time for the rest of the run.
--- - `token [--bytes N] [--hex]` prints N random bytes
---   (default 32, at most 1048576) as base64url without padding, or as hex.
--- - `int [-n N] <lo> <hi>` prints N integers (default one), uniform over
---   lo..hi inclusive. It draws by rejection, so no value is more likely
---   than another. The bounds may be negative (`int -5 5`); lo above hi is
---   refused.
--- - `pick [-n N] [file|-]` prints N distinct lines, and
---   `shuffle [file|-]` prints all of them, in an order drawn by
---   Fisher-Yates. A line ends at a newline, and a carriage return before
---   the newline is dropped (CRLF input reads as LF). An empty input has
---   no lines. Asking `pick` for more lines than there are cannot be done
---   (exit 5), and nothing is printed.
---
--- `-n` is at most 10000000; more is refused (exit 2). Ten million UUIDs
--- take about 40 seconds, and ten million integers about 15.
---
--- Randomness:
---
--- Everything secret-grade comes from the operating system's entropy
--- source ([`Rand.entropy`]), never from a seeded generator: uuid, token,
--- and the other commands without `--seed`. `--seed N` (int, pick,
--- shuffle) draws from `Rand.new(N)` instead, so a test or a script can
--- replay it. Seeded output is NOT secret, and `--seed` is refused with
--- uuid and token. A program draws from other distributions with
--- [`Rand.normal`] and [`Rand.gamma`].
---
--- Its standard output is data, and it prints no summary. It exits 0 when
--- it printed. It exits 2 for a command line that it refuses, and 5 for a
--- file it cannot read, a request it cannot meet, a failed write to
--- standard output or an entropy source that failed.
--- @public

local Flags = require("cosmic.flags")

--- `--seed` for a command whose output is secret.
local SECRET <const>: Flags.Option = { moved = "the output is secret, and a seed would make it replayable" }

local command: Flags.Command = {
  about = "uuids, tokens, integers, picks and shuffles",
  usage = "<int|pick|shuffle|token|uuid> ...",
  examples = {
    { line = "uuid", about = "a random UUID" },
    { line = "token", about = "a 32-byte token" },
    { line = "int 1 6", about = "roll a die" },
  },
  subcommands = {
    uuid = {
      about = "random UUIDs",
      spec = {
        ["--v4"] = { moved = "version 4 is what it prints without --v7" },
        ["--v7"] = { about = "version 7, time-ordered within a run, not version 4" },
        ["-n"] = { value = "n", about = "how many", integer = { min = 1, max = 10000000 }, default = "1" },
        ["--seed"] = SECRET,
      },
    },
    token = {
      about = "a random token",
      spec = {
        ["--bytes"] = { value = "n", about = "bytes of entropy", integer = { min = 1, max = 1048576 }, default = "32" },
        ["--hex"] = { about = "lowercase hex, not unpadded base64url" },
        ["--base64url"] = { moved = "base64url is what it prints without --hex" },
        ["--seed"] = SECRET,
      },
    },
    int = {
      about = "integers, uniform over lo..hi inclusive",
      usage = "[options] [--] <lo> <hi>",
      spec = {
        ["-n"] = { value = "n", about = "how many", integer = { min = 1, max = 10000000 }, default = "1" },
        ["--seed"] = { value = "n", about = "replayable, NOT secret", integer = {} },
      },
    },
    pick = {
      about = "distinct lines of a file",
      usage = "[options] [file|-]",
      spec = {
        ["-n"] = { value = "n", about = "how many", integer = { min = 1, max = 10000000 }, default = "1" },
        ["--seed"] = { value = "n", about = "replayable, NOT secret", integer = {} },
      },
    },
    shuffle = {
      about = "every line of a file, shuffled",
      usage = "[options] [file|-]",
      spec = {
        ["--seed"] = { value = "n", about = "replayable, NOT secret", integer = {} },
      },
    },
    normal = { moved = "a program draws one with `Rand.new(seed):normal(mean, stddev)`" },
    gamma = { moved = "a program draws one with `Rand.new(seed):gamma(shape, scale)`" },
  },
}

return command
