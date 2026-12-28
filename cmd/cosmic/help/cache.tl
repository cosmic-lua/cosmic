--- `cosmic cache` lists what cosmic keeps outside your project and can make or fetch again. Each line gives a cache's
--- size, name and path. With `--json`, each line is a JSON object with the size in bytes.
--- `cosmic cache clean [name...]` removes those caches.
---
--- - `tree` is this project's build directory: its databases, which are listed after it (`tree/build.db`), its tool
---   and its programs. The next build makes it again.
--- - `cores`, `build`, `verdicts`, `standalone`, `version`, `zig`, `zig-global`, `zig-project`, `vendor` and
---   `bootstrap` are caches that all projects share. The next run that needs one makes or downloads it again.
--- - `trees` is the build directories of other projects. `clean` removes them only when you name `trees`.
--- - `agent` is the home of the agent's programs. `cosmic agent policy clear-home` empties it, and `clean` does not.
---   `evals` holds results, and `clean` leaves it too.
--- - `temp-cores` is the `cores` cache in `TMPDIR` or `/tmp` when neither `HOME` nor `XDG_CACHE_HOME` is an absolute
---   path. `clean` leaves it. Remove it yourself.
--- - A name that starts with `$` is a variable that puts a cache at a path you chose. `clean` does not remove that
---   path.
---
--- `clean` with no name removes `tree` and the shared caches. It prints a line for each directory it removed, and for
--- each it left with the reason. It removes nothing while another `test`, `build` or tool rebuild uses a build
--- directory in your cache or in the cache that `COSMIC_BUILD_HOME` names. A build directory that another run begins
--- to use while `clean` runs stays. `clean` does not see other runs, such as a download by [`bin/zig`], which then
--- starts over.
---
--- `clean` removes only what cosmic makes. A directory with the name of a cache stays if any of these hold:
---
--- - it holds anything else
--- - it holds a path that a `COSMIC_` or `ZIG_` variable names
--- - it or its parent directory is a link
--- - other users can write there
---
--- `cosmic cache` stages and builds nothing, so it works in a project that does not build. The project is found as
--- `test` finds it.
--- @public

local Flags = require("cosmic.flags")

local since: Flags.Option = { value = "N", about = "keep rows used at or after this Unix nanosecond timestamp",
  integer = { min = 0 } }
local json: Flags.Option = { about = "print one versioned JSON maintenance report" }

local command: Flags.Command = {
  about = "list or remove what cosmic caches",
  usage = "[--json | clean [name...]]",
  examples = {
    { line = "", about = "list each cache with its size and path" },
    { line = "clean", about = "remove this project's build directory and the shared caches" },
    { line = "clean tree", about = "remove this project's build directory alone" },
  },
  subcommands = {
    list = { typed = "", about = "list each cache with its size and path", usage = "[--json]",
      spec = { ["--json"] = { about = "print a JSON object per cache, one a line: {name, path, bytes}" } } },
    clean = { about = "remove the caches named, or this project's build directory and the shared caches",
      usage = "[name...]" },
    -- What CI's cache steps run ([`internal/ci/cache_trim.tl`]), on the pinned release: the formats are this binary's.
    trim = {
      about = "trim the cache files named",
      usage = "<compiles|verdicts> ...",
      hidden = true,
      subcommands = {
        compiles = {
          about = "keep the compile and parse rows used since a time",
          usage = "--since-ns N [--json] PATH",
          spec = {
            ["--since-ns"] = since,
            ["--json"] = json,
          },
        },
        verdicts = {
          about = "keep the verdict rows used since a time, or all of them",
          usage = "(--since-ns N | --whole) [--json] PATH...",
          spec = {
            ["--since-ns"] = since,
            ["--whole"] = { about = "keep verdict rows whole, without vacuuming" },
            ["--json"] = json,
          },
        },
      },
    },
  },
}

return command
