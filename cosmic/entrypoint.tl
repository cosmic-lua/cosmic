--- What runs a file or a built binary: the shape neither `cosmic
--- <file.tl>`'s own `--help` line nor any single function's doc
--- comment states on its own, since no single function IS the rule --
--- `cmd/<name>/main.tl` is a path shape the build recognizes, not a
--- symbol of its own. `cosmic docs <word>` finds each field below
--- directly, the same way it finds any other symbol.
local record Entrypoint
  --- The tree is a project's working directory and everything under it, once a verb stages it. `cosmic <file.tl>`
  --- finds the modules that the file requires in the tree the file sits in: the working directory when the file is
  --- under it, or the file's own directory otherwise. `cosmic test` and `cosmic build` always build the tree in the
  --- working directory.
  tree: string
  --- When `require` on a file returns a function, that function is the file's entry point. It is called with one
  --- argument: an array of the command-line arguments after the program, indexed from 1 like any Lua array, so #argv
  --- and ipairs(argv) see only those arguments. Declare it as `{string}`: `return function(argv: {string}): integer`.
  --- The compiler refuses `#` and `ipairs` on `{integer:string}`, which is a map. The return value is the exit code:
  --- nil exits 0, and anything other than a whole number from 0 to 255 (or text naming one) exits 2. argv[0] holds
  --- the program's own name (the file's path under `cosmic <file.tl>`, or the name used to run a built binary), but
  --- ordinary array operations do not reach it. Length and loops start at 1, and [`cosmic.flags`] reads arguments
  --- from 1 and takes the program name separately. A program that needs its own path reads `arg[0]`, which holds the
  --- same name.
  argv: string
  --- A binary lives at cmd/<name>/main.tl in its own directory under cmd/. `cosmic build` writes bin/<name> in the
  --- tree's build directory for each binary in the tree, and builds the tree the same way `cosmic test` does. The
  --- binary requires the file and calls what it returns (see argv).
  cmd: string
  --- cmd/<name>/main.tl is a binary's source file. `cosmic cmd/<name>` runs it from source. `cosmic build` writes
  --- bin/<name> in the build directory from it (see cmd). If the file returns a function, that function is the entry
  --- point called with the command-line arguments (see argv).
  main: string
  --- A built binary (what cmd writes and main runs) is a shell launcher that locates its per-user cache before any
  --- Teal runs. It uses only the environment, never a file beside the binary, checking in order: an absolute
  --- `COSMIC_PORTABLE_CACHE`, an absolute `XDG_CACHE_HOME` (under `cosmic/cores`), an absolute `HOME` (under
  --- `.cache/cosmic/cores`, or `Library/Caches/cosmic/cores` on macOS), or a `cosmic-cores-<uid>` directory in an
  --- absolute `TMPDIR` or `/tmp`. This lets an empty environment still run, for both `cosmic` itself and every binary
  --- `cosmic build` produces.
  home: string
end

local entrypoint: Entrypoint = {
  tree = "tree", argv = "argv", cmd = "cmd", main = "main", home = "home",
}

return entrypoint
